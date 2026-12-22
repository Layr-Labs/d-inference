import CoreFoundation
import Foundation
import Jinja
import MLXLMCommon
import MLXLMServer

/// Prompt semantics of the pinned official GLM-5.3-Flash template, not a model
/// registration, raw-checkpoint repair or constrained-decoding capability.
enum GLM5NextPromptPolicy {
    /// The only recognized template: the one shipped in
    /// `EigenLabs/GLM-5.3-Flash-MLX-NVFP4-mtp`. It is the official template
    /// (`0c4099f3…`, still the golden rendering authority) with its four `.0.`
    /// attribute accesses written as `[0].`, because the pinned Swift-Jinja
    /// cannot parse the official spelling.
    static let templateSHA256 = "46b2e2137e2759355b3e0e3e90cf4bd172b568437a75588af5c457cc8c095b2e"

    static func applies(modelType: String?) -> Bool {
        modelType == "glm5_next" || modelType == "glm5_next_text" || modelType == "glm5_next_mtp"
    }

    /// `DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY`: history tool-call arguments and
    /// tool schemas in shapes vLLM's GLM-5.3 serving and the OpenAI API accept
    /// are served, by default: a number no JSON value holds exactly is read as
    /// `JSONValue` reads it, a repeated argument key keeps its last value, and
    /// GLM tool-call markers inside argument keys and strings are text. `0`,
    /// `off`, `false` or `no` restores refusing all three. Read once per process.
    static let referenceToolHistoryEnvironmentKey = "DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY"
    static let referenceToolHistoryEnabled = !ToolOutputLeniencySwitch.isOff(
        ProcessInfo.processInfo.environment[referenceToolHistoryEnvironmentKey])
    @TaskLocal static var referenceToolHistoryForTesting: Bool?
    static var referenceToolHistory: Bool { referenceToolHistoryForTesting ?? referenceToolHistoryEnabled }

    /// A JSON answer (`GLM5NextResponseFormat`) or a required/named call is
    /// withheld until it validates, with reasoning split on its typed channel.
    /// One Mac's media path withholds a JSON answer too; a forced call with
    /// media, and either with media on a pair, are refused (`prepareCompletion`).
    static func withholdsOutput(_ prepared: ToolChoicePromptPolicy.Prepared, modelType: String?) -> Bool {
        prepared.glmResponseFormat != nil || (applies(modelType: modelType) && prepared.requiresToolCall)
    }

    /// The caller declined the reasoning GLM still generates while thinking is
    /// on, as OpenRouter's `reasoning.exclude` documents: it is withheld from
    /// every frame and still counted as reasoning tokens. The prompt is
    /// unchanged.
    static func withholdsReasoning(_ controls: ChatTemplateControls, modelType: String?) -> Bool {
        applies(modelType: modelType) && controls.rawGLM5Controls.excludesReasoning
    }

    /// Whether generation starts inside the template's open `<think>` block.
    /// Controls the render would refuse report thinking on; such a request
    /// never generates.
    static func thinkingEnabled(request: OpenAIChatCompletionRequest, controls: ChatTemplateControls) -> Bool {
        (try? additionalContext(request: request, controls: controls))?[thinkingOffContextKey] == nil
    }

    /// Render-context key marking thinking-off (present only as `false`). The
    /// pinned template ignores it and always opens `<think>`;
    /// `GLM5NextThinkingTokenizer` reads it and closes that block with
    /// `</think>`, the empty block the template writes for an assistant turn
    /// without reasoning.
    static let thinkingOffContextKey = "enable_thinking"

    private static let contradictoryThinking =
        "thinking-off cannot be combined with a thinking-on switch, effort level or reasoning budget"

    /// The levels the template renders (`max` is its default); an effort's
    /// level is its row of `ReasoningEffort.glmLevel`.
    enum Effort: String, Sendable, Equatable {
        case low, high, max

        /// A `reasoning.max_tokens` budget selects the nearest level using the
        /// budgets OpenAI-compatible APIs conventionally give `low` (1,024) and
        /// `medium` (8,192). The template cannot enforce a token budget.
        init(reasoningBudget tokens: Int) {
            self = tokens <= 1024 ? .low : tokens <= 8192 ? .high : .max
        }
    }

    /// The effort a request names, read exactly as written, with `off` for
    /// `none`; nil for any other value or spelling, which is refused.
    private static func namedEffort(_ requested: String) -> ReasoningEffort? {
        requested == "off" ? ReasoningEffort.none : ReasoningEffort(rawValue: requested)
    }

    /// Request-local original declarations survive the legacy model-blind
    /// decoder. They are used only after provider-owned metadata selects GLM;
    /// never publish them in diagnostics, telemetry, or a model advertisement.
    /// A malformed shadowed alias must not disappear in permissive decoding.
    struct RawControls: Sendable, Equatable, Decodable {
        /// The first refused member; such controls never validate.
        private(set) var invalidReason: InferenceRefusalReason?
        var invalid: Bool { invalidReason != nil }
        /// The field of an effort that is none of the names, when it is the
        /// first refused member.
        private(set) var unknownEffort: ReasoningEffortField?
        /// A thinking-off switch or effort (`none`/`off`).
        var disablesThinking = false
        /// An explicit thinking-on switch (`true`), effort level or budget.
        var requestsThinking = false
        /// `reasoning.exclude: true`, `include_reasoning: false` or Anthropic's
        /// `thinking.display: "omitted"`: generate the reasoning, withhold it.
        var excludesReasoning = false
        var effort: Effort?
        var clearThinking: Bool?
        /// `clear_thinking` as OpenRouter's `reasoning.context` spells it:
        /// `current_turn` keeps only the reasoning returned after the last
        /// user turn (true), `all_turns` every turn's (false); `auto`, the
        /// default, is nil.
        var contextClearThinking: Bool?
        var hasOriginalTools = false
        var originalTools: [OpenAITool]?
        /// Reasoning returned on assistant turns as OpenRouter's `reasoning`
        /// or `reasoning_details`, which the SDK message drops; indexed like
        /// `messages`, nil when no message returned any.
        var returnedReasoning: [String?]?

        private struct Key: CodingKey {
            let stringValue: String
            init(_ value: String) { stringValue = value }
            init?(stringValue: String) { self.init(stringValue) }
            var intValue: Int? { nil }
            init?(intValue: Int) { return nil }
        }

        /// `reasoning` members that change nothing: Responses summary levels,
        /// because the full reasoning is returned for each, and OpenRouter's
        /// standard reasoning mode (`pro` selects a variant GLM does not have).
        private static let noOpReasoningMembers: [String: Set<String>] = [
            "summary": ["auto", "concise", "detailed"],
            "generate_summary": ["auto", "concise", "detailed"],
            "mode": ["standard"],
        ]

        init() {}
        init(from decoder: any Decoder) throws { self = Self.capture(from: decoder) }

        static func capture(from decoder: any Decoder) -> Self {
            var result = Self()
            do {
                let root = try decoder.container(keyedBy: Key.self)
                result.hasOriginalTools = root.contains(Key("tools"))
                // Each tool step records its reason and still ends the capture.
                do {
                    if result.hasOriginalTools {
                        _ = try root.decode(ExactSchemaValues.self, forKey: Key("tools"))
                    }
                } catch {
                    result.refuse(.invalidToolSchema)
                    throw error
                }
                do {
                    result.originalTools = try root.decodeIfPresent([OpenAITool].self, forKey: Key("tools"))
                } catch {
                    result.refuse(declaresNonFunctionTool(root) ? .unsupportedToolType : .invalidToolDeclaration)
                    throw error
                }
                do {
                    try ToolConstraintValidation.rejectReservedSchemaMetadata(
                        result.originalTools, allowInternalSchemaMetadata: false)
                } catch {
                    result.refuse(.reservedToolSchemaMetadata)
                    throw error
                }
                // History is not a control: an unreadable message is the SDK
                // decoder's to refuse, never this capture's.
                let returned = try? root.decodeIfPresent([ReturnedReasoning].self, forKey: Key("messages"))
                result.returnedReasoning = returned.flatMap { messages in
                    guard messages.contains(where: { $0.text != nil }) else { return nil }
                    var aligned: [String?] = []
                    aligned.reserveCapacity(messages.count)
                    for message in messages {
                        if let role = message.role, let content = message.content,
                            ClientBudgetMarkers.dropsMarkerOnlyMessage(role: role, content: content) {
                            continue
                        }
                        aligned.append(message.text)
                    }
                    return aligned
                }
                // OpenRouter's own fields (`reasoning`, its members,
                // `include_reasoning`, `thinking`) and OpenAI's
                // `reasoning_effort` may carry null for unset.
                func present(
                    _ values: KeyedDecodingContainer<Key>, _ key: String, nullable: Bool = false
                ) throws -> Bool {
                    guard values.contains(Key(key)) else { return false }
                    return try !(nullable && values.decodeNil(forKey: Key(key)))
                }
                func effort(
                    _ values: KeyedDecodingContainer<Key>, _ key: String, _ field: ReasoningEffortField,
                    nullable: Bool = false
                ) throws -> Effort? {
                    guard try present(values, key, nullable: nullable) else { return nil }
                    let requested = try values.decode(String.self, forKey: Key(key))
                    guard let named = GLM5NextPromptPolicy.namedEffort(requested) else {
                        if result.invalidReason == nil { result.unknownEffort = field }
                        throw GLM5NextPromptPolicy.invalid("unsupported reasoning effort", .unsupportedReasoningControl)
                    }
                    guard let effort = named.glmLevel else {
                        result.disablesThinking = true
                        return nil
                    }
                    result.requestsThinking = true
                    return effort
                }
                func clear(_ values: KeyedDecodingContainer<Key>) throws -> Bool? {
                    guard values.contains(Key("clear_thinking")) else { return nil }
                    return try values.decode(Bool.self, forKey: Key("clear_thinking"))
                }
                func budget(_ values: KeyedDecodingContainer<Key>, _ key: String) throws -> Effort {
                    let tokens = try values.decode(Int.self, forKey: Key(key))
                    guard tokens > 0 else {
                        throw GLM5NextPromptPolicy.invalid("reasoning budget must be positive", .unsupportedReasoningControl)
                    }
                    result.requestsThinking = true
                    return Effort(reasoningBudget: tokens)
                }
                // OpenRouter and template-kwargs thinking switches.
                func thinkingSwitch(
                    _ values: KeyedDecodingContainer<Key>, _ key: String, nullable: Bool = false
                ) throws {
                    guard try present(values, key, nullable: nullable) else { return }
                    if try values.decode(Bool.self, forKey: Key(key)) {
                        result.requestsThinking = true
                    } else {
                        result.disablesThinking = true
                    }
                }
                // Hidden reasoning: the value that returns reasoning is a no-op.
                func exclusionSwitch(
                    _ values: KeyedDecodingContainer<Key>, _ key: String, excludingValue: Bool,
                    nullable: Bool = false
                ) throws {
                    guard try present(values, key, nullable: nullable) else { return }
                    if try values.decode(Bool.self, forKey: Key(key)) == excludingValue {
                        result.excludesReasoning = true
                    }
                }
                if root.contains(Key("preserve_thinking")) { result.refuse(.unsupportedReasoningControl) }
                try thinkingSwitch(root, "enable_thinking")
                try exclusionSwitch(root, "include_reasoning", excludingValue: false, nullable: true)
                let topEffort = try effort(root, "reasoning_effort", .reasoningEffort, nullable: true)
                let topClear = try clear(root)
                // GLM's own API spelling, `{"type": "enabled"|"disabled",
                // "clear_thinking": Bool}`; a Boolean is the kwargs alias. The
                // coordinator's Anthropic Messages lowering forwards Anthropic's
                // object unchanged: `adaptive` enables thinking, `budget_tokens`
                // is OpenRouter's `reasoning.max_tokens`, and a `display` of
                // `omitted` hides the reasoning.
                var thinkingClear: Bool?
                var thinkingBudgetEffort: Effort?
                if try present(root, "thinking", nullable: true) {
                    if (try? root.decode(Bool.self, forKey: Key("thinking"))) != nil {
                        try thinkingSwitch(root, "thinking")
                    } else {
                        let thinking = try root.nestedContainer(keyedBy: Key.self, forKey: Key("thinking"))
                        if thinking.allKeys.contains(where: {
                            !["type", "clear_thinking", "budget_tokens", "display"].contains($0.stringValue)
                        }) {
                            result.refuse(.unsupportedReasoningControl)
                        }
                        if try present(thinking, "type") {
                            switch try thinking.decode(String.self, forKey: Key("type")) {
                            case "enabled", "adaptive": result.requestsThinking = true
                            case "disabled": result.disablesThinking = true
                            default: throw GLM5NextPromptPolicy.invalid("unsupported thinking type", .unsupportedReasoningControl)
                            }
                        }
                        if try present(thinking, "budget_tokens") {
                            thinkingBudgetEffort = try budget(thinking, "budget_tokens")
                        }
                        if try present(thinking, "display") {
                            switch try thinking.decode(String.self, forKey: Key("display")) {
                            case "summarized": break
                            case "omitted": result.excludesReasoning = true
                            default: throw GLM5NextPromptPolicy.invalid("unsupported thinking display", .unsupportedReasoningControl)
                            }
                        }
                        thinkingClear = try clear(thinking)
                    }
                }
                var nestedEffort: Effort?
                var budgetEffort: Effort?
                if try present(root, "reasoning", nullable: true) {
                    let reasoning = try root.nestedContainer(keyedBy: Key.self, forKey: Key("reasoning"))
                    for key in reasoning.allKeys
                    where !["effort", "enabled", "exclude", "max_tokens", "context"].contains(key.stringValue) {
                        guard try !reasoning.decodeNil(forKey: key) else { continue }
                        guard let accepted = noOpReasoningMembers[key.stringValue],
                            try accepted.contains(reasoning.decode(String.self, forKey: key))
                        else {
                            result.refuse(.unsupportedReasoningControl)
                            break
                        }
                    }
                    nestedEffort = try effort(reasoning, "effort", .reasoningObject, nullable: true)
                    try thinkingSwitch(reasoning, "enabled", nullable: true)
                    try exclusionSwitch(reasoning, "exclude", excludingValue: true, nullable: true)
                    if try present(reasoning, "context", nullable: true) {
                        switch try reasoning.decode(String.self, forKey: Key("context")) {
                        case "auto": break
                        case "all_turns": result.contextClearThinking = false
                        case "current_turn": result.contextClearThinking = true
                        default: throw GLM5NextPromptPolicy.invalid("unsupported reasoning context", .unsupportedReasoningControl)
                        }
                    }
                    if try present(reasoning, "max_tokens", nullable: true) {
                        budgetEffort = try budget(reasoning, "max_tokens")
                    }
                }
                var kwargsEffort: Effort?
                var kwargsClear: Bool?
                if root.contains(Key("chat_template_kwargs")) {
                    let kwargs = try root.nestedContainer(keyedBy: Key.self, forKey: Key("chat_template_kwargs"))
                    if kwargs.allKeys.contains(where: {
                        !["reasoning_effort", "clear_thinking", "enable_thinking", "thinking"]
                            .contains($0.stringValue)
                    }) { result.refuse(.unsupportedReasoningControl) }
                    kwargsEffort = try effort(kwargs, "reasoning_effort", .templateKwargs)
                    kwargsClear = try clear(kwargs)
                    try thinkingSwitch(kwargs, "enable_thinking")
                    try thinkingSwitch(kwargs, "thinking")
                }
                // An explicit effort, under any alias, wins over a budget.
                result.effort = nestedEffort ?? topEffort ?? kwargsEffort ?? budgetEffort ?? thinkingBudgetEffort
                result.clearThinking = topClear ?? kwargsClear ?? thinkingClear
            } catch {
                result.refuse(.unsupportedReasoningControl)
            }
            return result
        }

        private mutating func refuse(_ reason: InferenceRefusalReason) {
            invalidReason = invalidReason ?? reason
        }

        /// Whether a declared tool names a type other than `function`, the
        /// type `OpenAITool` assumes when none is given.
        private static func declaresNonFunctionTool(_ root: KeyedDecodingContainer<Key>) -> Bool {
            struct Declared: Decodable {
                let type: String
                init(from decoder: any Decoder) throws {
                    let values = try decoder.container(keyedBy: Key.self)
                    type = (try? values.decode(String.self, forKey: Key("type"))) ?? "function"
                }
            }
            let declared = try? root.decode([Declared].self, forKey: Key("tools"))
            return declared?.contains { $0.type != "function" } ?? false
        }

        func validate() throws {
            if let unknownEffort { throw MultiModelBatchSchedulerEngineError.unsupportedReasoningEffort(unknownEffort) }
            if let invalidReason {
                throw GLM5NextPromptPolicy.invalid(
                    "controls require reasoning_effort none/off/minimal/low/medium/high/xhigh/max, a positive integer reasoning.max_tokens, reasoning.context auto/all_turns/current_turn, reasoning.mode standard, and Boolean clear_thinking and reasoning switches",
                    invalidReason)
            }
            // Contradictory spellings are refused, never reconciled.
            guard !(disablesThinking && requestsThinking) else {
                throw GLM5NextPromptPolicy.invalid(GLM5NextPromptPolicy.contradictoryThinking, .contradictoryReasoningControls)
            }
            _ = try resolvedClearThinking(explicit: clearThinking)
        }

        /// Why `validate()` refuses these controls, or nil when it accepts
        /// them: the first refused member, else a contradiction.
        var refusalReason: InferenceRefusalReason? {
            do {
                try validate()
                return nil
            } catch {
                return invalidReason ?? .contradictoryReasoningControls
            }
        }

        /// The template's `clear_thinking`: the explicit Boolean, else the one
        /// `reasoning.context` spells, else `false`. A context that contradicts
        /// the explicit Boolean is refused.
        func resolvedClearThinking(explicit: Bool?) throws -> Bool {
            if let explicit, let contextClearThinking, explicit != contextClearThinking {
                throw GLM5NextPromptPolicy.invalid("reasoning.context cannot contradict clear_thinking", .contradictoryReasoningControls)
            }
            return explicit ?? contextClearThinking ?? false
        }

        /// The returned text of one message: its `reasoning` string, else its
        /// `reasoning_details` text entries in order. Summary and encrypted
        /// entries carry no text the template can replay. Role and string
        /// content let capture drop marker-only system/developer entries with
        /// the request's strip.
        private struct ReturnedReasoning: Decodable {
            let text: String?
            let role: String?
            let content: String?

            init(from decoder: any Decoder) {
                let values = try? decoder.container(keyedBy: Key.self)
                role = try? values?.decode(String.self, forKey: Key("role"))
                content = try? values?.decode(String.self, forKey: Key("content"))
                if let reasoning = try? values?.decode(String.self, forKey: Key("reasoning")), !reasoning.isEmpty {
                    text = reasoning
                    return
                }
                let details = (try? values?.decode([Detail].self, forKey: Key("reasoning_details"))) ?? []
                let joined = details.compactMap(\.text).joined()
                text = joined.isEmpty ? nil : joined
            }

            private struct Detail: Decodable {
                let text: String?

                init(from decoder: any Decoder) {
                    let values = try? decoder.container(keyedBy: Key.self)
                    let type = try? values?.decode(String.self, forKey: Key("type"))
                    text = type == "reasoning.text" ? try? values?.decode(String.self, forKey: Key("text")) : nil
                }
            }
        }
    }

    static func additionalContext(
        request: OpenAIChatCompletionRequest, controls: ChatTemplateControls
    ) throws -> [String: any Sendable] {
        let raw = controls.rawGLM5Controls
        try raw.validate()
        guard controls.preserveThinking == nil else { throw invalid("preserve_thinking is unsupported", .unsupportedReasoningControl) }
        var thinkingOff = raw.disablesThinking
        var thinkingOn = raw.requestsThinking
        func checked(_ value: String?, _ field: ReasoningEffortField) throws -> Effort? {
            guard let value else { return nil }
            guard let named = namedEffort(value) else {
                throw MultiModelBatchSchedulerEngineError.unsupportedReasoningEffort(field)
            }
            guard let effort = named.glmLevel else {
                thinkingOff = true
                return nil
            }
            thinkingOn = true
            return effort
        }
        let nested = try checked(request.reasoning?.effort, .reasoningObject)
        let top = try checked(controls.reasoningEffort, .reasoningEffort)
        for enabled in [request.reasoning?.enabled, controls.enableThinking].compactMap({ $0 }) {
            if enabled { thinkingOn = true } else { thinkingOff = true }
        }
        guard !(thinkingOff && thinkingOn) else {
            throw invalid(contradictoryThinking, .contradictoryReasoningControls)
        }
        let clearThinking = try raw.resolvedClearThinking(explicit: controls.clearThinking ?? raw.clearThinking)
        var context: [String: any Sendable] = [
            "reasoning_effort": (nested ?? top ?? raw.effort ?? .max).rawValue,
            "clear_thinking": clearThinking,
        ]
        if thinkingOff { context[thinkingOffContextKey] = false }
        return context
    }

    /// This is the text-contract path, not a family-wide media capability
    /// predicate. The media path (`EngineV2VisionPrefill.glm5NextUserInput`)
    /// normalizes a text-only copy through it, then restores symbolic media
    /// parts in its own owned preparation.
    static func normalizedTextInput(
        request rawRequest: OpenAIChatCompletionRequest,
        prepared input: ToolChoicePromptPolicy.Prepared,
        controls: ChatTemplateControls
    ) throws -> ProviderPromptContractPipeline.NormalizedInput {
        let request = ChatTemplateFixes.droppingClientBudgetMarkers(rawRequest)
        var prepared = input
        prepared.messages = ChatTemplateFixes.droppingClientBudgetMarkers(prepared.messages)
        let context = try additionalContext(request: request, controls: controls)
        // Neither mode is constrained here. Required/named choice renders the
        // forcing instruction already in `prepared.messages`, and a JSON
        // response_format the service's instruction message; the call or
        // answer is withheld and validated after generation
        // (`ToolConstraintValidation`, `GLM5NextResponseFormat`).
        guard request.responseFormat?.requiresJSONOutput != true || prepared.glmResponseFormat != nil else {
            throw invalid("JSON response_format requires its output validator", .unsupportedResponseFormat)
        }
        guard !MediaIngest.hasMedia(request) else { throw invalid("native media is not qualified", .nonTextContent) }
        for message in request.messages {
            if case .parts(let parts) = message.content {
                for part in parts {
                    guard case .text = part else { throw invalid("non-text content requires a verified native media owner", .nonTextContent) }
                }
            }
        }
        let originalTools = controls.rawGLM5Controls.hasOriginalTools
            ? controls.rawGLM5Controls.originalTools : request.tools
        try ToolConstraintValidation.rejectReservedSchemaMetadata(
            originalTools, allowInternalSchemaMetadata: false)
        guard (originalTools ?? []).allSatisfy({ $0.type == "function" }) else {
            throw invalid("only function tool declarations are supported", .unsupportedToolType)
        }
        // `strict` is not constrained decoding here: the template omits it and
        // every `auto` call is checked against its declared schema before it
        // is exposed (`ToolConstraintValidation.validate`), so a call that
        // breaks the schema fails the request instead of reaching the client.
        try validateHistory(request.messages)
        let returned = returnedReasoning(controls.rawGLM5Controls.returnedReasoning,
            request: request, prepared: prepared)

        // Unlike the generic sanitizer, this bridge keeps null object members
        // and array positions. The official template performs result ordering;
        // preserving the original messages also preserves their correlation IDs.
        let messages: [[String: any Sendable]] = try prepared.messages.enumerated().map { index, message in
            var value = message.templateMessageDict()
            if message.role == .assistant, message.reasoningContent == nil, let text = returned[index] {
                value["reasoning_content"] = text
            }
            if let calls = message.toolCalls {
                value["tool_calls"] = try calls.map { call -> [String: any Sendable] in
                    let arguments = try decodeHistoryArguments(call.function.arguments)
                    // The reference server renders these as text.
                    for (key, value) in arguments where !referenceToolHistory {
                        guard !key.isEmpty, !key.contains("<"), !key.contains(">") else {
                            throw invalid("history argument names must not contain native delimiters", .nativeDelimiterInHistory)
                        }
                        if case .string(let raw) = value,
                            ["<tool_call>", "</tool_call>", "<arg_key>", "</arg_key>", "<arg_value>", "</arg_value>"]
                                .contains(where: raw.contains) {
                            throw invalid("history string contains an ambiguous native delimiter", .nativeDelimiterInHistory)
                        }
                    }
                    return [
                        "id": call.id, "type": call.type,
                        "function": [
                            "name": call.function.name,
                            "arguments": jinjaObject(arguments.mapValues(jinjaValue)),
                        ] as [String: any Sendable],
                    ]
                }
            }
            return try value.mapValues { try templateValue($0) as any Sendable }
        }
        // A named choice offers only its function, as every other family's
        // prepared tools do.
        let visibleTools: [OpenAITool]?
        switch prepared.mode {
        case .none: visibleTools = nil
        case .named(let name): visibleTools = originalTools?.filter { $0.function.name == name }
        case .auto, .required: visibleTools = originalTools
        }
        let tools: [[String: any Sendable]]? = try visibleTools?.map {
            try $0.toolSpec().mapValues { try templateValue($0) as any Sendable }
        }
        return .init(messages: messages, tools: tools, additionalContext: context)
    }

    /// Captured returned reasoning aligned with `prepared.messages`, after
    /// marker-only system/developer turns are dropped from both. A JSON
    /// response_format adds the service's instruction turn after the leading
    /// system turns (`OpenAIResponseFormatSupport.preparedRequest`), and tool
    /// choice may prepend its own. A capture that does not align with the
    /// decoded messages is not applied.
    private static func returnedReasoning(
        _ captured: [String?]?, request: OpenAIChatCompletionRequest,
        prepared: ToolChoicePromptPolicy.Prepared
    ) -> [String?] {
        guard var captured else { return Array(repeating: nil, count: prepared.messages.count) }
        // The inserted turn is the last of the leading system turns.
        let instructionIndex = (request.messages.firstIndex { $0.role != .system } ?? request.messages.endIndex) - 1
        if request.responseFormat?.requiresJSONOutput == true, captured.count + 1 == request.messages.count,
            instructionIndex >= 0 {
            captured.insert(nil, at: instructionIndex)
        }
        let offset = prepared.messages.count - request.messages.count
        guard captured.count == request.messages.count, (0...1).contains(offset) else {
            return Array(repeating: nil, count: prepared.messages.count)
        }
        return Array(repeating: nil, count: offset) + captured
    }

    /// Results pair with calls by ID only: the template never renders a
    /// result's `name`, so it is not compared with the call's function.
    private static func validateHistory(_ messages: [OpenAIChatMessage]) throws {
        var pending = Set<Data>()
        var completed = Set<Data>()
        for message in messages {
            if message.role == .tool {
                guard message.toolCalls?.isEmpty != false,
                    let id = message.toolCallID, pending.contains(Data(id.utf8)),
                    completed.insert(Data(id.utf8)).inserted
                else { throw invalid("tool results must match a preceding call ID exactly once", .unmatchedToolResult) }
                continue
            }
            guard pending == completed else { throw invalid("history is missing a tool result", .unansweredToolCall) }
            pending = []
            completed = []
            if let calls = message.toolCalls, !calls.isEmpty {
                guard message.role == .assistant else { throw invalid("only assistant messages may carry tool_calls", .invalidToolHistory) }
                for call in calls {
                    guard !call.id.isEmpty, pending.insert(Data(call.id.utf8)).inserted,
                        call.type == "function", ToolChoicePromptPolicy.isValidFunctionName(call.function.name)
                    else { throw invalid("history calls require unique IDs and named function payloads", .invalidToolHistory) }
                }
            }
        }
        guard pending == completed else { throw invalid("history is missing a tool result", .unansweredToolCall) }
    }

    /// The native codec's strict JSON value parser reads first, so arguments it
    /// accepts render exactly as before. With `referenceToolHistory`, what it
    /// refuses is read again as the reference server reads it
    /// (`GLM5NextHistoryArguments`); anything that is not one JSON object is
    /// refused either way.
    static func decodeHistoryArguments(_ raw: String) throws -> [String: MLXLMCommon.JSONValue] {
        // A call without arguments, as vLLM and the other native families read it.
        guard !raw.isEmpty else { return [:] }
        if let arguments = nativeHistoryArguments(raw) { return arguments }
        if referenceToolHistory, let arguments = GLM5NextHistoryArguments.object(raw) { return arguments }
        throw invalid("history arguments require a complete, exactly representable JSON object", .invalidToolArguments)
    }

    /// The fixed outer frame is internal data plumbing, never a model prompt;
    /// schema checks stay on, so nothing but the one declared argument parses.
    static func nativeHistoryArguments(_ raw: String) -> [String: MLXLMCommon.JSONValue]? {
        let frame = "<tool_call>_glm5_history<arg_key>arguments</arg_key><arg_value>"
            + raw + "</arg_value></tool_call>"
        let argumentSchema: [String: any Sendable] = ["type": "object"]
        let properties: [String: any Sendable] = ["arguments": argumentSchema]
        let parameters: [String: any Sendable] = ["type": "object", "properties": properties]
        let function: [String: any Sendable] = ["name": "_glm5_history", "parameters": parameters]
        let tools: [[String: any Sendable]] = [["function": function]]
        guard let call = GLM5ToolCallParser(grammarOnly: false).parse(content: frame, tools: tools),
            case .object(let arguments)? = call.function.arguments["arguments"]
        else { return nil }
        return arguments
    }

    /// Bound schema nesting before the typed tool schema decodes. With
    /// `referenceToolHistory` a number is read as the typed schema reads it;
    /// otherwise a number the typed schema would round is refused. No schema
    /// values are retained by this probe.
    private struct ExactSchemaValues: Decodable {
        init(from decoder: any Decoder) throws {
            guard decoder.codingPath.count <= 128 else { throw invalid("tool schema exceeds nesting bound", .invalidToolSchema) }
            let value = try decoder.singleValueContainer()
            if value.decodeNil() || (try? value.decode(Bool.self)) != nil
                || (try? value.decode(String.self)) != nil { return }
            if (try? value.decode([String: Self].self)) != nil { return }
            if (try? value.decode([Self].self)) != nil { return }
            if GLM5NextPromptPolicy.referenceToolHistory {
                // The typed schema's numeric reading (`JSONValue`: Int, then
                // Double), on this scalar only, so the bound above still holds.
                if (try? value.decode(Int.self)) != nil { return }
                _ = try value.decode(Double.self)
                return
            }
            let original = try value.decode(Decimal.self)
            let typed = try value.decode(MLXLMCommon.JSONValue.self)
            let encoded = try JSONEncoder().encode(typed)
            guard try JSONDecoder().decode(Decimal.self, from: encoded) == original else {
                throw invalid("tool schema contains an inexact number", .invalidToolSchema)
            }
        }
    }

    private static func jinjaValue(_ value: MLXLMCommon.JSONValue) -> Jinja.Value {
        switch value {
        case .null: .null
        case .bool(let value): .boolean(value)
        case .int(let value): .int(value)
        case .double(let value): .double(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(jinjaValue))
        case .object(let values): jinjaObject(values.mapValues(jinjaValue))
        }
    }

    private static func jinjaObject(_ values: [String: Jinja.Value]) -> Jinja.Value {
        .object(.init(uniqueKeysWithValues: values.sorted { $0.key < $1.key }))
    }

    private static func templateValue(_ value: any Sendable) throws -> Jinja.Value {
        if let value = value as? Jinja.Value { return value }
        let typeName = String(reflecting: type(of: value))
        if value is NSNull || (typeName.hasPrefix("MLXLMServer.") && typeName.split(separator: ".").last == "JSONNull") {
            return .null
        }
        if let value = value as? String { return .string(value) }
        if let value = value as? NSNumber {
            if CFGetTypeID(value) == CFBooleanGetTypeID() { return .boolean(value.boolValue) }
            if let integer = value as? Int { return .int(integer) }
            guard value.doubleValue.isFinite else { throw invalid("nonfinite template number", .invalidRequestField) }
            return .double(value.doubleValue)
        }
        if let values = value as? [String: any Sendable] { return jinjaObject(try values.mapValues(templateValue)) }
        if let values = value as? [any Sendable] { return .array(try values.map(templateValue)) }
        throw invalid("unsupported native template value", .invalidRequestField)
    }

    private static func invalid(
        _ detail: String, _ refusal: InferenceRefusalReason
    ) -> MultiModelBatchSchedulerEngineError {
        .invalidToolPayload("GLM5: " + detail, refusal: refusal)
    }
}
