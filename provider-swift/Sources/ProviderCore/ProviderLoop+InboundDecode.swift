// Inbound chat-request decoding. Accepts the upstream OpenAI shape
// (`OpenAIChatCompletionRequest`) and, on the cold path, normalises a
// handful of valid-but-strictly-rejected OpenAI shapes (hosted/custom
// tools, content-less messages, the `developer` role) before retrying.
//
// #252: the previous implementation fell back to the legacy
// `ChatCompletionRequest` decoder inside the `catch` and threw *its*
// error, masking the real reason the primary decode failed — the classic
// "Key 'function' not found … tools[0]" red herring that comes from the
// legacy `ToolDefinition` decoder, not the parser that actually runs
// first. The legacy lift also silently dropped `tools` whenever it
// succeeded. Both problems are gone here: we surface the primary
// decoder's error, and we preserve tools/content through the
// normalisation retry (see ``InboundChatNormalization``).

import Foundation
import MLXLMServer

extension ProviderLoop {

    /// Decode an inbound chat request into the upstream
    /// `OpenAIChatCompletionRequest`.
    ///
    /// Fast path: a strict decode, unchanged for well-formed requests
    /// (zero overhead, identical behaviour). Cold path: if the strict
    /// decode fails, normalise the known valid-but-rejected OpenAI shapes
    /// and retry. We never substitute a misleading fallback error — if
    /// normalisation can't repair the body, the strict-decoder error is
    /// surfaced as-is.
    internal static func decodeOpenAIRequest(
        _ data: Data,
        modelType: String? = nil
    ) throws -> OpenAIChatCompletionRequest {
        try checkedInboundRequest(decodeRepairedOpenAIRequest(repairedRequestBody(data, modelType: modelType)))
    }

    /// `decodeOpenAIRequest` plus the body extensions, equal to the separate
    /// calls. When the repairs leave the body untouched (requests without
    /// tools or legacy function calls, or tool requests whose schemas already
    /// carry explicit types under `ToolSchemaNormalization.passthroughEnabled`),
    /// one parse serves the strict request and every extension instead of five.
    ///
    /// Pass `nestingAlreadyChecked: true` only when the caller already ran
    /// `JSONNestingLimit.refuses(data)` on the exact same bytes (e.g.
    /// `ProviderLoop.handleInferenceRequest`), avoiding a duplicate full-body
    /// byte scan on the admission hot path.
    internal static func decodeInboundChatRequest(
        _ data: Data,
        nestingAlreadyChecked: Bool = false
    ) throws -> InboundChatRequest {
        let repaired = try repairedRequestBody(data, nestingAlreadyChecked: nestingAlreadyChecked)
        if repaired == data,
            let decoded = try? JSONDecoder().decode(InboundChatRequest.self, from: data)
        {
            return InboundChatRequest(
                request: try checkedInboundRequest(decoded.request),
                extensions: decoded.extensions.capturingTemplateJSON(from: data))
        }
        // The extensions always come from the original bytes, like the
        // per-field extractors; the request keeps the strict and repair paths.
        return InboundChatRequest(
            request: try checkedInboundRequest(decodeRepairedOpenAIRequest(repaired)),
            extensions: InboundChatExtensions(from: data).capturingTemplateJSON(from: data))
    }

    private static func checkedInboundRequest(
        _ request: OpenAIChatCompletionRequest
    ) throws -> OpenAIChatCompletionRequest {
        guard !JSONNestingLimit.refusesToolCallArguments(in: request.messages) else {
            throw JSONNestingLimit.argumentsRefusal
        }
        return ChatTemplateFixes.droppingClientBudgetMarkers(request)
    }

    private static func repairedRequestBody(
        _ data: Data,
        modelType: String? = nil,
        nestingAlreadyChecked: Bool = false
    ) throws -> Data {
        // Every parse below recurses per JSON level; refuse a body that could
        // exhaust the caller's task stack before one runs (skipped when the
        // admission handler already checked the exact same bytes).
        if !nestingAlreadyChecked {
            guard !JSONNestingLimit.refuses(data) else { throw JSONNestingLimit.refusal }
        }
        // Inject default `type`s into tool parameter schemas so a Gemma-style
        // chat template's `{{ value['type'] | upper }}` can't crash on a typeless
        // property (DAR-130). No-op for requests without tools.
        let glm = GLM5NextPromptPolicy.applies(modelType: modelType)
        if glm {
            try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: data).validate()
        }
        // Only provider-owned model metadata may select the native raw-schema
        // path. Legacy model-blind callers retain their existing decode shape;
        // the request-local GLM capsule restores original declarations later,
        // after the acquired slot's model_type has been checked.
        let data = glm ? data : ToolSchemaNormalization.ensureParameterTypes(in: data)
        // Legacy assistant `function_call` is an unknown field to the upstream
        // decoder, so normalize it before the strict fast path can silently drop
        // it and leave a following tool/function result orphaned for Harmony.
        return try InboundChatNormalization.normalizeLegacyFunctionCalls(in: data)
    }

    private static func decodeRepairedOpenAIRequest(
        _ data: Data
    ) throws -> OpenAIChatCompletionRequest {
        let decoder = JSONDecoder()
        do {
            return try decoder.decode(AliasedChatRequest.self, from: data).request
        } catch let primaryError {
            let normalized: Data
            do {
                normalized = try InboundChatNormalization.normalize(data)
            } catch let roleError as MultiModelBatchSchedulerEngineError {
                // A clear, typed 400 (e.g. an unsupported role naming the
                // offending value) is more useful than the raw decoder
                // error — surface it directly.
                throw roleError
            } catch {
                // The body isn't a JSON object we can repair. Surface the
                // genuine strict-decoder error, never a masked fallback.
                throw primaryError
            }
            // Re-run the strict decoder on the repaired body. If it still
            // fails, that error is the real, unmasked problem: hosted
            // tools, content-less messages, and role aliases have already
            // been handled, so it cannot be the #252 `tools[0].function`
            // red herring.
            return try decoder.decode(AliasedChatRequest.self, from: normalized).request
        }
    }

    /// Recover Qwen3.8 template controls that intentionally are not protocol
    /// fields. Each optional field is decoded independently so one malformed
    /// value never discards another valid control. The top-level
    /// `enable_thinking` spelling wins over the equivalent
    /// `chat_template_kwargs` spelling; the typed nested `reasoning.enabled`
    /// is applied later and wins over both.
    internal static func extractChatTemplateControls(
        from data: Data
    ) -> ChatTemplateControls {
        ((try? JSONDecoder().decode(ChatTemplateControls.self, from: data)) ?? .init())
            .capturingTemplateJSON(from: data)
    }

    /// OpenAI `logprobs` / `top_logprobs` for this request. Like
    /// `reasoning_effort` and the cache scope, neither field is on the
    /// upstream `OpenAIChatCompletionRequest`, so decode them straight from
    /// the sealed body. Returns nil unless `logprobs == true` (per the
    /// OpenAI contract `top_logprobs` is only meaningful alongside it);
    /// `topLogprobs` passes through un-clamped — the engine translation
    /// (`EngineV2Translation.topLogprobs`) owns the 1...20 clamp policy.
    /// Consumed by the v2 engine path only; legacy serving ignores it.
    internal static func extractLogprobsSpec(
        from data: Data
    ) -> (topLogprobs: Int?, requested: Bool)? {
        InboundChatExtensions(from: data).logprobsSpec
    }

    /// OpenAI `logit_bias` / `seed` for this request. Like `reasoning_effort`,
    /// the cache scope, and the logprobs spec, neither field is on the upstream
    /// `OpenAIChatCompletionRequest`, so decode them straight from the sealed
    /// body. Returns nil when the request carries neither field (the common
    /// case — zero allocation downstream). The two fields are probed
    /// independently so a malformed value for one (e.g. a negative `seed`,
    /// which cannot decode as UInt64) never discards the other. Consumed by
    /// the v2 engine path only; legacy serving ignores both (unchanged
    /// behavior).
    internal static func extractSamplingOverrides(
        from data: Data
    ) -> EngineV2SamplingOverrides? {
        InboundChatExtensions(from: data).samplingOverrides
    }

    /// Prompt-token floor for requests whose usage chunk never arrived (cancelled
    /// stream / upstream regression). Re-runs the engine's exact applyChatTemplate
    /// path so the count matches what was prefilled; VLM parts aren't in the text
    /// template so vision under-counts (a floor, never an overcharge). 0 on failure.

    internal static func promptTokenFloor(
        request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle,
        modelType: String?,
        templateControls: ChatTemplateControls
    ) -> Int {
        let strippedRequest = ChatTemplateFixes.droppingClientBudgetMarkers(request)
        guard let request = try? templateControls.restoringOriginalRequest(strippedRequest, modelType: modelType),
            let prepared = try? ToolChoicePromptPolicy.prepare(request, modelType: modelType) else { return 0 }
        if modelType == "mimo_v2" || GLM5NextPromptPolicy.applies(modelType: modelType)
            || ((TemplateJSONOrder.asks(templateControls.templateJSON)
                || TemplateJSONOrder.rendersCallerArguments(modelType: modelType)) && !MediaIngest.hasMedia(request))
            || GemmaPromptContract.rendersParts(request, modelType: modelType, controls: templateControls) {
            return (try? ProviderPromptContractPipeline.tokenize(
                prepared: prepared, request: request, tokenizer: tokenizer.inner,
                modelType: modelType, templateControls: templateControls).count) ?? 0
        }
        let messages = prepared.messages.map { $0.templateMessageDict() }
        let toolSpecs = GPTOSSToolSchemaRender.renderedTools(prepared.tools, declared: templateControls.declaredTools,
            modelId: request.model, modelType: modelType)?.map { $0.toolSpec() }
        let additionalContext = MultiModelBatchSchedulerEngine.templateAdditionalContext(
            for: request, controls: templateControls, modelType: modelType,
            hasMedia: MediaIngest.hasMedia(request),
            requiresToolCall: prepared.requiresToolCall)
        // Must mirror the production tokenize path (sanitize JSON
        // null / Optional leaves) so this recount matches what was prefilled
        // and doesn't itself throw on a null-bearing request.
        let fixContext = ChatTemplateFixContext(
            modelId: request.model, modelType: modelType,
            dropToolNulls: templateControls.dropsSharedToolNulls(modelType: modelType))
        guard let ids = try? tokenizer.inner.applyChatTemplate(
            messages: ChatTemplateFixes.normalizeMessages(messages, context: fixContext),
            tools: ChatTemplateFixes.normalizeTools(
                toolSpecs, context: fixContext, declared: templateControls.declaredTools),
            additionalContext: additionalContext
        ) else { return 0 }
        return ids.count
    }

    /// The engine admission view of a request's token envelope: the templated
    /// prompt recount (``promptTokenFloor`` — the same applyChatTemplate path
    /// the engine prefills) plus the output reservation the scheduler applies
    /// (`max_tokens`, or ``schedulerDefaultMaxTokens`` when the request omits
    /// one). Feeds the busy-wait forecast on enriched token-budget rejections
    /// (`CapacityRejectionEnrichment.enrich`). nil when the recount fails
    /// (e.g. the failure WAS a render error) — no honest envelope exists, so
    /// no forecast is invented.
    internal static func admissionTokenEnvelope(
        request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle,
        modelType: String?,
        templateControls: ChatTemplateControls
    ) -> Int64? {
        let promptFloor = promptTokenFloor(
            request: request,
            tokenizer: tokenizer,
            modelType: modelType,
            templateControls: templateControls)
        guard promptFloor > 0 else { return nil }
        let (envelope, overflow) = promptFloor.addingReportingOverflow(
            max(0, request.maxTokens ?? schedulerDefaultMaxTokens))
        guard !overflow else { return nil }
        return Int64(exactly: envelope)
    }
}

/// The admission path's reads of one decrypted chat body.
struct InboundChatRequest: Decodable {
    let request: OpenAIChatCompletionRequest
    let extensions: InboundChatExtensions

    /// Sealed coordinator chat only. Use the effective choice from the request
    /// that will actually be served and the unrepaired bytes for authored keys.
    static func inklingPropertyRefusal(
        body: Data, request: OpenAIChatCompletionRequest, modelType: String?
    ) -> InferenceRefusalReason? {
        guard Inkling2PromptContract.applies(modelType: modelType),
            request.tools?.count == 1, request.tools?.first?.type == "function",
            request.toolChoice == nil || request.toolChoice == .mode(.auto),
            NemotronSuperOrderedJSON.hasSingleFunctionPropertyCollision(in: body)
        else { return nil }
        return .invalidToolSchema
    }

    init(request: OpenAIChatCompletionRequest, extensions: InboundChatExtensions) {
        self.request = request
        self.extensions = extensions
    }

    /// The strict request and its extensions from the same parse.
    init(from decoder: any Decoder) throws {
        request = try AliasedChatRequest(from: decoder).request
        extensions = InboundChatExtensions(decoder: decoder)
    }
}

/// Sealed-body fields outside the upstream request shape. Each decodes
/// independently, so one malformed value never discards another.
struct InboundChatExtensions {
    private struct LogprobsProbe: Decodable {
        let logprobs: Bool?
        let top_logprobs: Int?
    }
    private struct BiasProbe: Decodable { let logit_bias: [String: Float]? }
    /// A negative integer seed is its bit pattern (`SeedAnyInteger`).
    private struct SeedProbe: Decodable { let seed: SeedAnyInteger.Value? }
    private struct CompletionTokensProbe: Decodable { let max_completion_tokens: Int? }

    private(set) var templateControls = ChatTemplateControls()
    private(set) var logprobsSpec: (topLogprobs: Int?, requested: Bool)?
    private(set) var samplingOverrides: EngineV2SamplingOverrides?
    /// The coordinator's sealed copy of the attempt's prefix-cache identity;
    /// it applies only with the frame's matching receipt nonce.
    private(set) var sealedPrefixCache: SealedPrefixCacheMetadata?
    /// The sealed member's `cache_policy`, whatever its nonce or scope.
    private(set) var cachePolicy: RequestCachePolicy = .default
    /// The coordinator's sealed exact prompt token carry, when it sent one.
    private(set) var promptTokenCarry: SealedPromptTokenCarry?
    /// The client's `_darkbloom_blind` binding of a blind request body.
    private(set) var blindBinding: SealedBlindBinding.Lookup = .absent
    /// `max_completion_tokens`, which a blind request body may carry in place
    /// of `max_tokens`; the upstream request shape reads only `max_tokens`.
    private(set) var maxCompletionTokens: Int?
    /// The coordinator's resume id for this request (`_darkbloom_resume_id`,
    /// `RequestResume`). Like `_darkbloom_cache`, the member never reaches
    /// the model: the request decoders ignore it.
    private(set) var resumeID: String?

    init(from data: Data) {
        struct Whole: Decodable {
            let extensions: InboundChatExtensions
            init(from decoder: any Decoder) throws { extensions = InboundChatExtensions(decoder: decoder) }
        }
        if let whole = try? JSONDecoder().decode(Whole.self, from: data) { self = whole.extensions }
    }

    /// These extensions with the ordered tool declarations of `data`, the
    /// bytes they were decoded from.
    func capturingTemplateJSON(from data: Data) -> Self {
        var copy = self
        copy.templateControls = templateControls.capturingTemplateJSON(from: data)
        return copy
    }

    init(decoder: any Decoder) {
        templateControls = (try? ChatTemplateControls(from: decoder)) ?? .init()
        if let probe = try? LogprobsProbe(from: decoder), probe.logprobs == true {
            logprobsSpec = (topLogprobs: probe.top_logprobs, requested: true)
        }
        let rawBias = (try? BiasProbe(from: decoder))?.logit_bias
        let bias = (rawBias?.isEmpty == false) ? rawBias : nil
        let seed = (try? SeedProbe(from: decoder))?.seed?.seed
        if bias != nil || seed != nil {
            samplingOverrides = EngineV2SamplingOverrides(logitBias: bias, seed: seed)
        }
        let cacheProbe = try? SealedPrefixCacheMetadata.BodyProbe(from: decoder)
        sealedPrefixCache = cacheProbe?.value
        cachePolicy = cacheProbe?.cachePolicy ?? .default
        promptTokenCarry = (try? SealedPromptTokenCarry.BodyProbe(from: decoder))?.value
        blindBinding = SealedBlindBinding.lookup(decoder: decoder)
        maxCompletionTokens = (try? CompletionTokensProbe(from: decoder))?.max_completion_tokens
        resumeID = (try? RequestResume.BodyProbe(from: decoder))?.value
    }
}
