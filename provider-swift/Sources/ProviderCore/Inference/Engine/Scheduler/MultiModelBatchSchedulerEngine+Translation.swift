// Copyright © 2026 Eigen Labs.
//
// OpenAI ⇄ internal `ChatCompletionRequest` translation, plus the
// dict-shape renderer that feeds `MLXLMCommon.Tokenizer.applyChatTemplate`.
//
// Split out of `MultiModelBatchSchedulerEngine.swift` because the
// shape mapping is mechanical and benefits from being navigable in
// isolation when adding new OpenAI fields (e.g. a future `seed`
// plumbing fix — see the KNOWN DEVIATION comment below).

import Foundation
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation

/// Template-only controls recovered from the sealed OpenAI body. They remain
/// out-of-band because the upstream request type does not model the top-level
/// model-specific fields. `enableThinking` is already resolved across top-level and
/// `chat_template_kwargs`; the typed request's nested `reasoning.enabled`
/// remains authoritative for its supported families. GLM retains its own exact
/// effort/clear_thinking evidence, and Flint its reasoning-control and
/// visibility evidence, until actual model metadata selects that path.
public struct ChatTemplateControls: Sendable, Equatable {
    public let reasoningEffort: String?
    public let enableThinking: Bool?
    public let preserveThinking: Bool?
    public let clearThinking: Bool?
    public private(set) var promptDate: PromptRenderDate?
    /// A positive OpenRouter `reasoning.max_tokens` budget. The typed request
    /// drops it, so it is recovered from the raw body: a budget asks for
    /// reasoning even without an explicit thinking switch.
    public let reasoningBudgetTokens: Int?
    // Included in synthesized equality: refusal evidence cannot be erased by
    // comparing only the permissively decoded legacy control fields.
    var rawMiMoControls = MiMoV26RawControlEvidence()
    var rawMiMoTools = MiMoV26ToolEvidence()
    var rawGLM5Controls = GLM5NextPromptPolicy.RawControls()
    var rawFlintControls = FlintRequestPolicy.RawControls()
    /// The body declined the reasoning it may still ask for:
    /// `reasoning.exclude` true or `include_reasoning` false
    /// (`Inkling2PromptContract.declinesReasoning`).
    var declinesReasoning = false
    /// Whether the body asked for Transformers' tool JSON, and its tool
    /// declarations in their own order (`TemplateJSONOrder`).
    var templateJSON = TemplateJSONOrder.Evidence()
    /// The body's own `stream`; nil when the controls were not read from a
    /// body. The coordinator path serves every request as a stream and the
    /// coordinator reassembles a complete one (`StrictToolCallPolicy`).
    var clientStreams: Bool?
    /// The body asked for OpenAI `logprobs` (`logprobs: true`, a JSON boolean
    /// only). Read from the body like `stream`; false when the controls were
    /// not read from a body (`Qwen4LogprobsThinkingDefault`).
    var logprobsRequested = false
    /// The body has a `developer` message. Decoding aliases the role to
    /// `system`, so the evidence comes from the body itself: Muse Glimmer's
    /// reference servers merge system messages only when one is present
    /// (`MuseGlimmerReferencePrompt`).
    var hasDeveloperMessage = false
    /// The Gemma 4 prompt contract the coordinator asked for
    /// (`askingGemmaPromptContract`): 2 renders the template's text parts
    /// (`GemmaPromptContract`); nil renders version 1, as before.
    private(set) var gemmaPromptContract: Int?
    private(set) var unplannedGemmaParts = false
    /// Set from the authenticated frame, before any cold-cache fallback.
    /// Local requests have no coordinator normalization contract.
    private(set) var dropToolNulls = false
    /// The coordinator asked this request to answer at once
    /// (`InferenceRequest.answerPrefill`, `Inkling2AnswerPrefill`). Only the
    /// authenticated coordinator frame sets it, never a body.
    private(set) var answerPrefillHint = false

    public init(
        reasoningEffort: String? = nil,
        enableThinking: Bool? = nil,
        preserveThinking: Bool? = nil,
        clearThinking: Bool? = nil,
        promptDate: PromptRenderDate? = nil,
        reasoningBudgetTokens: Int? = nil
    ) {
        self.reasoningEffort = reasoningEffort
        self.enableThinking = enableThinking
        self.preserveThinking = preserveThinking
        self.clearThinking = clearThinking
        self.promptDate = promptDate
        self.reasoningBudgetTokens = reasoningBudgetTokens
    }

    /// The body's tool declarations before ingress normalization
    /// (`Prepared.declaredTools`).
    var declaredTools: [OpenAITool]? { rawMiMoTools.declaredTools }

    func withPromptDate(_ date: PromptRenderDate) -> Self {
        var copy = self
        copy.promptDate = date
        return copy
    }

    func withRawMiMoControls(_ evidence: MiMoV26RawControlEvidence) -> Self {
        var copy = self
        copy.rawMiMoControls = evidence
        return copy
    }

    func withRawGLM5Controls(_ evidence: GLM5NextPromptPolicy.RawControls) -> Self {
        var copy = self
        copy.rawGLM5Controls = evidence
        return copy
    }

    func withRawFlintControls(_ evidence: FlintRequestPolicy.RawControls) -> Self {
        var copy = self
        copy.rawFlintControls = evidence
        return copy
    }

    /// The controls with the ordered tool declarations of `body`, the bytes
    /// they were decoded from, when it asked for Transformers' tool JSON.
    /// A body that declares tools also gives its declarations as sent
    /// (`TemplateJSONOrder.Evidence.declarations`).
    func capturingTemplateJSON(from body: Data) -> Self {
        var copy = self
        copy.templateJSON = templateJSON.capturing(body: body, declaresTools: declaresTools)
        return copy
    }

    /// The decoded body declares at least one tool a template can render.
    private var declaresTools: Bool { declaredTools?.isEmpty == false }

    /// `capturingTemplateJSON` for a local API request, which
    /// `DARKBLOOM_TEMPLATE_JSON=transformers` also asks for.
    func capturingLocalTemplateJSON(
        from body: Data, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Self {
        var copy = self
        copy.templateJSON = templateJSON.askingLocally(environment: environment)
            .capturing(body: body, declaresTools: declaresTools, environment: environment)
        return copy
    }

    /// The controls a coordinator request renders with. A request the
    /// coordinator planned for its prompt cache (it carries a cache scope or
    /// receipt nonce) renders the prompt the plan was made for, without
    /// Transformers' tool JSON: a prompt the plan does not expect contradicts
    /// its cache receipts, and a caller could set the field through a
    /// coordinator that forwards it.
    /// The declarations as sent stay: a family that renders them
    /// (`TemplateJSONOrder.callerArgumentModelTypes`) does so on every
    /// request, and its plan renders them the same way. An unplanned request
    /// whose body the coordinator key-sorted renders Qwen4's declarations in
    /// their restored order (`ToolOrderRestore`).
    func servingCoordinatorRequest(planned: Bool, counted: Bool = false, restoresToolOrder: Bool = ToolOrderRestore.enabled,
        contractPreservesToolNulls: Bool = false, nullCompatibility: Bool = CoordinatorToolNulls.enabled) -> Self {
        var copy = self
        // Both v9 and v10 drop nulls on the shared renderer. Only a future
        // negotiated contract can opt in, never a field in the caller's JSON.
        copy.dropToolNulls = nullCompatibility && !contractPreservesToolNulls
        guard planned else {
            copy.unplannedGemmaParts = !counted && Gemma4SystemPartsRender.enabled
            guard restoresToolOrder, templateJSON.declarationsKeySorted else { return copy }
            copy.templateJSON.restoresDeclarationOrder = true
            return copy
        }
        guard templateJSON != .init() else { return copy }
        copy.templateJSON = .init(declarations: templateJSON.declarations)
        return copy
    }

    /// The controls a coordinator `inference_request` renders with: the prompt
    /// its plan was made for, in the Gemma 4 prompt contract the frame asks
    /// for, with the frame's answer-at-once hint and the request's date.
    func servingCoordinatorRequest(
        planned: Bool, gemmaPromptContract: Int?, counted: Bool = false, answerPrefill: Bool = false,
        enabled: Bool = GemmaPromptContract.enabled, at now: Date = Date()
    ) -> Self {
        servingCoordinatorRequest(planned: planned, counted: counted || gemmaPromptContract != nil)
            .askingGemmaPromptContract(gemmaPromptContract, enabled: enabled)
            .askingAnswerPrefill(answerPrefill)
            .resolvingPromptDate(at: now)
    }

    /// The controls with the coordinator's answer-at-once hint
    /// (`InferenceRequest.answerPrefill`).
    func askingAnswerPrefill(_ hint: Bool) -> Self {
        guard hint else { return self }
        var copy = self
        copy.answerPrefillHint = true
        return copy
    }

    /// The controls with the Gemma 4 prompt contract a coordinator request
    /// carries: version 2 only while this provider advertises it, else as
    /// before. Only the authenticated coordinator frame sets it, never a body.
    func askingGemmaPromptContract(
        _ version: Int?, enabled: Bool = GemmaPromptContract.enabled
    ) -> Self {
        guard enabled, version == GemmaPromptContract.partsVersion else { return self }
        var copy = self
        copy.gemmaPromptContract = version
        return copy
    }

    func resolvingPromptDate(at now: Date = Date()) -> Self {
        promptDate == nil ? withPromptDate(.capture(at: now)) : self
    }

    var effortDisablesThinking: Bool {
        reasoningEffort.map(ReasoningEffort.switchesThinkingOff) ?? false
    }

    var hasExplicitThinkingControl: Bool {
        enableThinking != nil || reasoningEffort != nil
    }

    /// The native planner always applies both defaults. When a local rollback
    /// changes the prompt, serve without the plan or its receipt identity.
    func compatiblePlan(_ plan: RemotePrefixCacheContext, for request: OpenAIChatCompletionRequest,
                        modelType: String?, maxCompletionTokens: Int? = nil) -> RemotePrefixCacheContext {
        guard plan.cacheEnabled || plan.receiptNonce != nil, let modelType,
              Qwen4SmallLimitThinkingDefault.modelTypes.contains(modelType) else { return plan }
        // The RC always folds in the positive alias. Taking the minimum again
        // is idempotent when decode already applied it, and recovers it on rollback.
        let plannerLimit = MaxCompletionTokens.effectiveLimit(
            maxTokens: request.maxTokens, maxCompletionTokens: maxCompletionTokens)
        let cold = RemotePrefixCacheContext(cacheScope: nil, cacheReceiptNonce: nil)
        guard plannerLimit == request.maxTokens else { return cold }
        guard !usesProviderAnswerFirst(request, modelType: modelType),
              usesProviderAnswerFirst(request, modelType: modelType, planner: true),
              !MediaIngest.hasMedia(request) else { return plan }
        return cold
    }

    func usesProviderAnswerFirst(_ request: OpenAIChatCompletionRequest, modelType: String?,
                                 planner: Bool = false) -> Bool {
        guard !hasExplicitThinkingControl, request.reasoning?.enabled == nil, request.reasoning?.effort == nil,
              reasoningBudgetTokens == nil else { return false }
        return (logprobsRequested && Qwen4LogprobsThinkingDefault.applies(modelType: modelType,
            enabled: planner || Qwen4LogprobsThinkingDefault.enabledInProcess))
            || Qwen4SmallLimitThinkingDefault.applies(modelType: modelType, maxTokens: request.maxTokens,
                enabled: planner || Qwen4SmallLimitThinkingDefault.currentlyEnabled)
    }
}

extension MultiModelBatchSchedulerEngine {

    static func templateAdditionalContext(
        for request: OpenAIChatCompletionRequest,
        controls: ChatTemplateControls,
        modelType: String? = nil,
        hasMedia: Bool = false,
        requiresToolCall: Bool = false
    ) -> [String: any Sendable]? {
        // Responses translates its typed effort into the same request field.
        // Preserve it ahead of raw-body effort aliases; explicit thinking
        // booleans retain their existing precedence over effort shorthands.
        let effort = request.reasoning?.effort ?? controls.reasoningEffort
        var context: [String: any Sendable] = [:]
        if let date = controls.promptDate {
            context.merge(date.templateContext()) { _, pinned in pinned }
        }
        if MuseGlimmerModelPolicy.isModelType(modelType) {
            // Its template reads one reasoning control and no thinking switch.
            context.merge(MuseGlimmerRequestPolicy.templateContext(
                effort: effort, request: request, controls: controls)) { _, strength in strength }
            return context.isEmpty ? nil : context
        }
        let fixContext = ChatTemplateFixContext(
            modelId: request.model,
            modelType: modelType)

        // Reviewed precedence: the typed nested control wins over both raw-body
        // aliases; explicit booleans win over effort shorthands; only the
        // none/off/0 spellings disable through reasoning_effort. `minimal`
        // reasons, at the model's lowest level, and is not rewritten to false.
        if requiresToolCall && Qwen35TemplateFix.applies(to: fixContext)
            && !ToolChoiceEnforcementPolicy.nativeStructuredTarget(fixContext)
            && !Qwen35TemplateFix.preservesForcedThinking(fixContext)
        {
            // Keep the existing prompt contract unless the Qwen reasoning-first
            // route is opted in. That route already separates the thought from
            // the call and validates forced calls before exposing them.
            context["enable_thinking"] = false
        } else if let nested = request.reasoning?.enabled {
            context["enable_thinking"] = nested
        } else if let explicit = controls.enableThinking {
            context["enable_thinking"] = explicit
        } else if ChatTemplateControls(reasoningEffort: effort).effortDisablesThinking {
            context["enable_thinking"] = false
        } else if ReasoningEffortPolicy.effortSetsThinkingSwitch(modelType: modelType),
            let thinking = effort.flatMap(ReasoningEffort.init(clientValue:))?.oneDepthThinking
        {
            // Gemma 4 and DiffusionGemma have a thinking switch and no effort
            // level: every effort but `none` turns it on.
            context["enable_thinking"] = thinking
        } else if hasMedia && controls.enableThinking == nil && effort == nil {
            // Qwen templates default thinking on. Grounded media defaults off
            // only when the caller supplied no thinking control at all.
            context["enable_thinking"] = false
        } else if request.responseFormat?.requiresJSONOutput == true
            && Qwen35TemplateFix.applies(to: fixContext)
            && controls.enableThinking == nil && effort == nil
            && controls.reasoningBudgetTokens == nil
        {
            // A JSON answer follows the reasoning block, and Qwen's default
            // thinking routinely spends the caller's max_tokens before any
            // JSON is written. JSON response formats therefore use the
            // no-thinking prompt unless the caller supplied a thinking
            // control or a reasoning budget. The coordinator prompt sidecar
            // mirrors this rule.
            context["enable_thinking"] = false
        } else if controls.usesProviderAnswerFirst(request, modelType: modelType) {
            // Keep the answer and its logprobs reachable within the output limit.
            context["enable_thinking"] = false
        }
        if let effort {
            context["reasoning_effort"] = ReasoningEffortPolicy.templateEffort(
                effort, modelID: request.model, modelType: modelType, thinking: context["enable_thinking"] as? Bool)
        } else if Inkling2PromptContract.withholdsReasoning(request, controls: controls, modelType: modelType) {
            // Inkling 2 has no thinking switch: a caller's thinking off is its
            // lowest effort. A default above (media) is not the caller's and
            // keeps the template's own effort.
            context["reasoning_effort"] = ReasoningEffort.none.rawValue
        }
        if let preserveThinking = controls.preserveThinking {
            context["preserve_thinking"] = preserveThinking
        }
        return context.isEmpty ? nil : context
    }

    /// Translate an upstream `OpenAIChatCompletionRequest` into the
    /// internal `ChatCompletionRequest` submitted through EngineV2.
    ///
    /// This text translator collapses multimodal parts; production media
    /// requests are intercepted and prepared before reaching it.
    ///
    /// `seed` and `logit_bias` now travel on the upstream OpenAI request shape,
    /// so standalone local serving preserves them. The coordinator serving
    /// path also decodes them directly from the sealed body through
    /// `ProviderLoop.extractSamplingOverrides`; a supplied sealed-body overlay
    /// remains authoritative to preserve that authenticated boundary.
    /// `logprobs`/`topLogprobs` overlay the OpenAI knobs of the same names
    /// onto the internal shape; on the coordinator path they arrive via
    /// `EngineV2LogprobsPlumbing`. `engineStopStrings: false` withholds `stop`
    /// from the engine's raw-text holdback when a native constraint owns it.
    static func translate(
        openAIRequest request: OpenAIChatCompletionRequest,
        defaultMaxTokens: Int,
        logprobs: Bool? = nil,
        topLogprobs: Int? = nil,
        logitBias: [String: Float]? = nil,
        seed: UInt64? = nil,
        engineStopStrings: Bool = true,
        nativeReasoningBudget: NativeReasoningBudget? = nil
    ) -> ChatCompletionRequest {
        let stop: StopSequences? = {
            guard engineStopStrings, let stops = request.stop, !stops.isEmpty else { return nil }
            return .multiple(stops)
        }()
        var translated = ChatCompletionRequest(
            model: request.model,
            messages: request.messages.map { msg in
                ChatMessage(role: msg.role.rawValue, content: msg.content.text)
            },
            temperature: request.temperature,
            top_p: request.topP,
            top_k: request.topK,
            max_tokens: request.maxTokens,
            repetition_penalty: request.repetitionPenalty,
            presence_penalty: request.presencePenalty,
            frequency_penalty: request.frequencyPenalty,
            stream: request.stream,
            stop: stop,
            seed: seed ?? request.seed,
            tools: nil,
            tool_choice: nil,
            response_format: nil,
            user: nil,
            logit_bias: logitBias ?? request.logitBias,
            logprobs: logprobs,
            top_logprobs: topLogprobs,
            min_p: request.minP
        )
        translated.nativeReasoningBudget = nativeReasoningBudget
        return translated
    }
}

extension OpenAIChatMessage {
    /// Render this message in the dict shape expected by
    /// ``MLXLMCommon.Tokenizer/applyChatTemplate(messages:tools:additionalContext:)``.
    /// Mirrors the helper used by ``MLXBatchedEngineServerEngine`` so the
    /// chat template sees the same fields regardless of which path the
    /// request takes.
    func templateMessageDict() -> [String: any Sendable] {
        var entry: [String: any Sendable] = [
            "role": role.rawValue,
            "content": textContent,
        ]
        if let name { entry["name"] = name }
        if let toolCallID { entry["tool_call_id"] = toolCallID }
        if let toolCalls, !toolCalls.isEmpty {
            entry["tool_calls"] = toolCalls.map { call -> [String: any Sendable] in
                [
                    "id": call.id,
                    "type": call.type,
                    "function": [
                        "name": call.function.name,
                        // Decode to an object so the chat template renders tool calls correctly (#249).
                        "arguments": decodeToolCallArguments(call.function.arguments),
                    ] as [String: any Sendable],
                ]
            }
        }
        if let reasoningContent { entry["reasoning_content"] = reasoningContent }
        return entry
    }
}
