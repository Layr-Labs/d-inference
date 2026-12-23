// Copyright © 2026 Eigen Labs.

import MLXLMServer

enum ToolChoicePromptPolicy {
    struct Prepared: Sendable {
        var messages: [OpenAIChatMessage]
        let tools: [OpenAITool]?
        let mode: ToolConstraintMode
        let compiledTools: [CompiledToolSchema]?
        let allowsParallelCalls: Bool
        let allowedToolNames: Set<String>
        /// Exact-Flint JSON content contract (`FlintResponseFormat`). When
        /// present, no call is allowed.
        var responseFormat: JSONAnswerFormat? = nil
        /// GLM JSON content contract: the answer is withheld and validated.
        var glmResponseFormat: GLM5NextResponseFormat? = nil
        /// A GLM request served by a cluster pair. Set by the scheduler from
        /// the acquired slot's engine, never from the request. Forced tool
        /// choice, JSON output and withheld reasoning are served alike on
        /// every GLM slot; a pair also asks for at most one call when
        /// automatic choice has `parallel_tool_calls: false`
        /// (`singleCallInstruction`); a response keeps only its first call
        /// (`ParallelToolCallPolicy.admitted`).
        var glm5PairPostValidation = false
        /// The caller's declarations as sent, before ingress normalization
        /// (`ToolSchemaNormalization`) filled in render types. Validation of
        /// `auto` calls reads these; nil falls back to `tools`.
        var declaredTools: [OpenAITool]? = nil
        /// The request's model id and the loaded `model_type`, for the tool
        /// call guard's Draft 7 reading and its counts (`ToolCallSchemaGuard`).
        /// Set by the serving path.
        var guardModelID: String? = nil
        var guardModelType: String? = nil
        /// A forced call's parameters fall outside the compiled subset and
        /// the family forces a call without a schema grammar
        /// (`ForcedToolWiden`): `compiledTools` is nil, and its arguments are
        /// held to the caller's schema only for a `strict` function.
        var forcedSchemaUncompiled = false
        /// A forced call's parameters fall outside the compiled subset and
        /// the family's grammar holds them widened (`ForcedToolWiden
        /// .widenedTools`): `compiledTools` is that superset, and the
        /// arguments are held to the caller's schema only for a `strict`
        /// function.
        var forcedSchemaWidened = false
        /// The declarations the call parser reads arguments with
        /// (`ToolArgumentSchemas.reading`): `tools`, each with the caller's
        /// parameters instead of their render types. Nil reads `tools`.
        var argumentTools: [OpenAITool]? = nil
        /// An answer the engine cut at the token limit ends as a normal
        /// `length` finish, as generated (`TokenLimitCutPolicy`).
        var cutAnswersEndAtLength = TokenLimitCutPolicy.endsAtLength
        /// A response the token limit ended finishes `length` even after whole
        /// calls (`LengthFinishWithCallsPolicy`). The forwarder sets it for an
        /// Inkling 2 or Gemma 4 `auto` request with declared tools (`keepingLength`).
        var lengthFinishWithCalls = LengthFinishWithCallsPolicy.keepsLength(inklingAutoTools: false)
        /// The client streams and the switch is on: a `strict` call that fails
        /// its check once the response has started leaves as generated
        /// (`StrictToolCallPolicy`). Set by the serving path, which knows the
        /// client's own `stream`.
        var strictCallsAsGenerated = false
        /// The client itself streams (the request's `stream`; on the
        /// coordinator path, which serves every request as a stream, the
        /// body's own). Forced Gemma 4, Qwen 3.5–3.8 and GPT-OSS calls stream
        /// only to such a client (`ToolStreamPreparation`); one that does not
        /// keeps the complete-call output.
        var clientStreams = false
        /// A Qwen4-35B-A3B request (`Qwen4ToolArgumentChecks`) or a Gemma 4 one
        /// (`GemmaToolArgumentChecks`): its tool-call checks assert a string's
        /// `format` and a non-literal `pattern`, as OpenRouter's tool-call
        /// validator does, whatever the two global switches say
        /// (`ToolConstraintValidation.withArgumentChecks`). Set by `prepare`.
        var assertsArgumentFormats = false
        /// A Gemma 4 request whose checks assert `format` and `pattern`
        /// (`GemmaToolArgumentChecks`). Set by `prepare`.
        var assertsGemmaArgumentFormats = false
        /// A forced Gemma 4 call outside the compiled subset, served uncompiled
        /// or under a widened grammar (`ForcedToolWiden`), is held to the
        /// caller's schema as sent while nothing has left when its checks
        /// assert formats: it does not stream (`ToolStreamPreparation`), and a
        /// call that is not `strict` is checked too
        /// (`ToolConstraintValidation`), so a `format`, `pattern` or bound the
        /// grammar dropped is refused before the response starts.
        var checksForcedCallsBeforeStart: Bool {
            guard assertsGemmaArgumentFormats, forcedSchemaUncompiled || forcedSchemaWidened else { return false }
            switch mode {
            case .required, .named: return true
            case .auto, .none: return false
            }
        }
        /// Keep the incremental parser's consistency checks, but publish each call
        /// whole when the caller requested strict validation and started-call leniency is off.
        private(set) var buffersStrictQwen36Calls = false

        mutating func configureClientStream(_ streams: Bool, request: OpenAIChatCompletionRequest, modelType: String?,
                                           returnsStrictAsGenerated: Bool = StrictToolCallPolicy.returnsAsGenerated) {
            clientStreams = streams
            // Under `ToolCallSchemaGuard` a failing call never leaves, strict or not.
            strictCallsAsGenerated = streams && returnsStrictAsGenerated && !ToolCallSchemaGuard.isEnabled
            buffersStrictQwen36Calls = streams && !returnsStrictAsGenerated && mode == .auto
                && request.model == "qwen3.6-35b-a3b-vl-mtp-mxfp8" && modelType == "qwen3_5_moe"
                && !MediaIngest.hasMedia(request)
                && (declaredTools ?? tools)?.contains { $0.function.strict == true } == true
        }

        /// Inkling 2 `auto` calls are checked like `strict` ones until the
        /// response starts, so one that breaks the declaration is refused while
        /// the request can still go to another Mac (`InklingAutoCallCheck`).
        /// Set by the serving path.
        var validatesAutoCallsBeforeStart = false
        /// Native Inkling auto only. A local retry inherits this flag even
        /// though the sampler frames its second attempt as required.
        var checksEveryInklingCall = false
        var settlesGemmaFrameAtLimit = GemmaAutoCallCheck.frameAtLimitEnabled
        /// A first attempt's same-Mac retry row (`InklingAutoCallRetry.Row`),
        /// told when a call is refused for `format` or `pattern` alone, so
        /// Gemma 4's resample can serve it (`GemmaFormatResample`). Set by the
        /// serving path.
        var autoCallRow: InklingAutoCallRetry.Row?

        /// `autoCallRow` when Gemma 4's resample or chosen-tool retry admitted
        /// it: a check that refuses this attempt's calls tells it why.
        var refusalRow: InklingAutoCallRetry.Row? {
            autoCallRow.flatMap { $0.admittedForResample || $0.admittedForChosenToolRetry ? $0 : nil }
        }

        /// The engine cut the answer at the token limit (`finishReason`
        /// `length`) and it ends as a normal `length` finish.
        func cutAtLimit(finishReason: String) -> Bool { cutAnswersEndAtLength && finishReason == "length" }

        /// This request with `lengthFinishWithCalls` set by whether it is an
        /// Inkling 2 or Gemma 4 `auto` request with declared tools
        /// (`LengthFinishWithCallsPolicy.appliesByDefault`, `.keepsLength`).
        func keepingLength(inklingAutoTools: Bool, setting: Bool? = LengthFinishWithCallsPolicy.processSetting) -> Self {
            var copy = self
            copy.lengthFinishWithCalls = LengthFinishWithCallsPolicy.keepsLength(
                inklingAutoTools: inklingAutoTools, setting: setting)
            return copy
        }

        var requiresToolCall: Bool {
            switch mode {
            case .required, .named: true
            case .none, .auto: false
            }
        }

        /// `auto` without `strict` returns the model's calls as generated,
        /// as OpenAI and vLLM do: an undeclared name, arguments off the
        /// schema and streamed argument text that does not parse reach the
        /// client instead of failing a response that has already started.
        /// A function declared `strict: true` keeps every call of the request
        /// validated, and a request that declares no tools never receives a
        /// call. `parallel_tool_calls: false` holds either way.
        var returnsAutoCallsAsGenerated: Bool {
            guard mode == .auto, let tools, !tools.isEmpty else { return false }
            return !tools.contains { $0.function.strict == true }
        }

        /// Once a streamed response has started, `strict` calls leave as
        /// generated too when `strictCallsAsGenerated` (`StrictToolCallPolicy`).
        /// Before it starts, `validatesAutoCallsBeforeStart` keeps every call
        /// of the request validated.
        func returnsAutoCallsAsGenerated(afterResponseStarted started: Bool) -> Bool {
            guard mode == .auto, let tools, !tools.isEmpty else { return false }
            // Every call is checked before it leaves (`ToolCallSchemaGuard`).
            if ToolCallSchemaGuard.isEnabled { return false }
            if checksEveryInklingCall || (validatesAutoCallsBeforeStart && !started) { return false }
            return !tools.contains { $0.function.strict == true } || (started && strictCallsAsGenerated)
        }

        /// The choice as a serving path checks its output: with what only
        /// the client's own body says, which the typed request (normalized,
        /// and on the coordinator path always a stream) no longer holds. No
        /// argument has a default, so every owner that validates calls (the
        /// scheduler, Nemotron 3.5 Super's plan) states all three and none
        /// can leave one out.
        ///
        /// - Parameters:
        ///   - declaredTools: the body's declarations as sent (`declaredTools`).
        ///   - clientStreams: the body's own `stream` (`clientStreams`).
        ///   - returnsStrictCallsAsGenerated: this owner lets a `strict` call
        ///     that fails its check leave as generated once a streaming
        ///     client's response has started (`StrictToolCallPolicy`).
        func serving(declaredTools: [OpenAITool]?, clientStreams: Bool, returnsStrictCallsAsGenerated: Bool) -> Self {
            var prepared = self
            prepared.declaredTools = declaredTools
            prepared.clientStreams = clientStreams
            prepared.strictCallsAsGenerated = returnsStrictCallsAsGenerated && clientStreams
            return prepared
        }
    }

    static func prepare(
        _ rawRequest: OpenAIChatCompletionRequest,
        modelType: String? = nil,
        allowInternalSchemaMetadata: Bool = true,
        glm5PairPostValidation: Bool = false,
        museReferencePrompt: Bool = MuseGlimmerReferencePrompt.current
    ) throws -> Prepared {
        let request = ChatTemplateFixes.droppingClientBudgetMarkers(rawRequest)
        let responseFormat = try FlintResponseFormat.resolve(request, modelType: modelType)
        var choice = try prepareToolChoice(
            request, modelType: modelType, allowInternalSchemaMetadata: allowInternalSchemaMetadata,
            appendsInstructions: MuseGlimmerReferencePrompt.appendsInstructions(
                modelType: modelType, enabled: museReferencePrompt))
        // GLM on a pair: `parallel_tool_calls: false` with automatic choice
        // asks for at most one call; the response keeps only its first.
        if glm5PairPostValidation, choice.mode == .auto, !choice.allowsParallelCalls,
           choice.tools?.isEmpty == false {
            choice = Prepared(messages: appendingToLastUser(singleCallInstruction, in: choice.messages),
                tools: choice.tools, mode: choice.mode, compiledTools: choice.compiledTools,
                allowsParallelCalls: false, allowedToolNames: choice.allowedToolNames)
        }
        choice.glm5PairPostValidation = glm5PairPostValidation
        choice.clientStreams = request.stream == true
        choice.glmResponseFormat = try GLM5NextResponseFormat.resolve(request, modelType: modelType)
        choice.assertsArgumentFormats = Qwen4ToolArgumentChecks.applies(modelType: modelType)
            || GemmaToolArgumentChecks.applies(modelType: modelType)
        choice.assertsGemmaArgumentFormats = GemmaToolArgumentChecks.applies(modelType: modelType)
        guard let responseFormat else { return choice }
        // Recursive's Flint contract: tools plus a response format get only the
        // response format, whatever tool_choice asked for. The prompt renders
        // exactly as it would without the format (Flint keeps the original
        // messages and the declared tools), so the coordinator sidecar's mirror
        // needs no format rule; only generation changes: no call is allowed.
        var prepared = choice.tools?.isEmpty == false
            ? Prepared(
                messages: choice.messages, tools: choice.tools, mode: .none, compiledTools: nil,
                allowsParallelCalls: false, allowedToolNames: [])
            : choice
        prepared.clientStreams = choice.clientStreams
        prepared.assertsArgumentFormats = choice.assertsArgumentFormats
        prepared.assertsGemmaArgumentFormats = choice.assertsGemmaArgumentFormats
        prepared.responseFormat = responseFormat
        return prepared
    }

    static let singleCallInstruction =
        "If you call a tool in this response, call exactly one tool once; make any further call after its result."

    private static func prepareToolChoice(
        _ request: OpenAIChatCompletionRequest,
        modelType: String?,
        allowInternalSchemaMetadata: Bool,
        appendsInstructions: Bool
    ) throws -> Prepared {
        try validateToolNames(request.tools)
        let allowsParallelCalls = request.parallelToolCalls ?? true
        // These exact native text paths enforce required/named framing in the
        // sampler. Keep the trained template and original messages instead of
        // injecting a second tool-only instruction into system and user text.
        // Schema/name/cardinality checks remain mandatory. Flint is selected by
        // its verified artifact type alone: ToolConstraintFactory installs its
        // native constraint for every exact-Flint request or refuses it, and
        // FlintRequestPolicy refuses media. Keep this predicate synchronized
        // with the coordinator prompt sidecar and contract version.
        let nativeFramingHandlesChoice = modelType == "flint"
            || (Qwen4ModelIdentity.isQualified(request.model, nativeModelType: modelType)
                && !MediaIngest.hasMedia(request))
        switch request.toolChoice {
        case nil, .mode(.auto):
            try ToolConstraintValidation.rejectReservedSchemaMetadata(
                request.tools,
                allowInternalSchemaMetadata: allowInternalSchemaMetadata)
            return Prepared(
                messages: request.messages,
                tools: request.tools,
                mode: .auto,
                compiledTools: try? ToolConstraintSchemaCompiler.compile(
                    tools: request.tools, mode: .auto),
                allowsParallelCalls: allowsParallelCalls,
                allowedToolNames: Set(request.tools?.map(\.function.name) ?? []))

        case .mode(.none):
            let instruction = "Do not call any tool. Answer the user directly without emitting a tool call."
            return Prepared(
                messages: appendsInstructions
                    ? MuseGlimmerReferencePrompt.appendingInstruction(instruction, to: request.messages)
                    : addingInstruction(instruction, to: request.messages),
                tools: nil,
                mode: .none,
                compiledTools: nil,
                allowsParallelCalls: false,
                allowedToolNames: [])

        case .mode(.required):
            guard let tools = request.tools, !tools.isEmpty else {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "tool_choice 'required' needs at least one declared tool", refusal: .invalidToolChoice)
            }
            let instruction: String
            if tools.count == 1, let name = tools.first?.function.name {
                if allowsParallelCalls {
                    instruction =
                        "Call the declared function '\(name)' now. You must emit one or more '\(name)' tool calls with valid "
                        + "arguments before any final answer, even when the user's request does not require the tool. "
                        + parallelCallsInstruction(function: name)
                        + "Your entire response must consist of tool calls; a text answer is forbidden. For any required "
                        + "string argument without an obvious value, use the user's request text."
                } else {
                    instruction =
                        "Call the declared function '\(name)' now. You must emit a tool call with valid "
                        + "arguments before any final answer, even when the user's request does not require the tool. "
                        + "Your entire response must be the tool call; a text answer is forbidden. For any required "
                        + "string argument without an obvious value, use the user's request text."
                }
            } else {
                if allowsParallelCalls {
                    instruction =
                        "Call one or more of the declared tools now. You must emit one or more tool calls with valid arguments "
                        + "before any final answer, even when the user's request does not require a tool. "
                        + parallelCallsInstruction(function: nil)
                        + "Your entire response must consist of tool calls; a text answer is forbidden."
                } else {
                    instruction =
                        "Call one of the declared tools now. You must emit a tool call with valid arguments "
                        + "before any final answer, even when the user's request does not require a tool. "
                        + "Your entire response must be the tool call; a text answer is forbidden."
                }
            }
            let (compiled, widened) = try compileConstrainedTools(
                tools, mode: .required, modelId: request.model, modelType: modelType)
            var prepared = Prepared(
                messages: nativeFramingHandlesChoice ? request.messages
                    : forcingInstruction(instruction, in: request.messages, appends: appendsInstructions),
                tools: tools,
                mode: .required,
                compiledTools: compiled,
                allowsParallelCalls: allowsParallelCalls,
                allowedToolNames: Set(tools.map(\.function.name)))
            prepared.forcedSchemaUncompiled = compiled == nil
            prepared.forcedSchemaWidened = widened
            return prepared

        case .function(let name):
            guard let selected = request.tools?.first(where: { $0.function.name == name }) else {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "tool_choice names an undeclared function", refusal: .invalidToolChoice)
            }
            let instruction: String
            if allowsParallelCalls {
                instruction =
                    "Call the declared function '\(name)' now. You must emit one or more '\(name)' tool calls with "
                    + "valid arguments before any final answer, even when another function seems more relevant. "
                    + parallelCallsInstruction(function: name)
                    + "Your entire response must consist of '\(name)' tool calls; a text answer is forbidden. For any required "
                    + "string argument without an obvious value, use the user's request text."
            } else {
                instruction =
                    "Call the declared function '\(name)' now. You must emit a '\(name)' tool call with "
                    + "valid arguments before any final answer, even when another function seems more relevant. "
                    + "Your entire response must be that tool call; a text answer is forbidden. For any required "
                    + "string argument without an obvious value, use the user's request text."
            }
            let (compiled, widened) = try compileConstrainedTools(
                [selected], mode: .named(name), modelId: request.model, modelType: modelType)
            var prepared = Prepared(
                messages: nativeFramingHandlesChoice ? request.messages
                    : forcingInstruction(instruction, in: request.messages, appends: appendsInstructions),
                tools: [selected],
                mode: .named(name),
                compiledTools: compiled,
                allowsParallelCalls: allowsParallelCalls,
                allowedToolNames: [name])
            prepared.forcedSchemaUncompiled = compiled == nil
            prepared.forcedSchemaWidened = widened
            return prepared
        }
    }

    /// Required means at least one call, not exactly one. Preserve the user's
    /// requested independent calls when parallel output is allowed; never ask
    /// the model to invoke every declaration merely because it is available.
    private static func parallelCallsInstruction(function: String?) -> String {
        let selection = function.map { " to '\($0)'" } ?? " from the declared tools"
        return "Include all independent calls\(selection) requested by the user in this response. "
            + "Do not stop after the first call or wait for results between independent calls. "
    }

    private static func validateToolNames(_ tools: [OpenAITool]?) throws {
        var names = Set<String>()
        for tool in tools ?? [] {
            guard isValidFunctionName(tool.function.name) else {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "tool function names must match ^[a-zA-Z0-9_-]{1,64}$", refusal: .invalidToolDeclaration)
            }
            guard names.insert(tool.function.name).inserted else {
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "tool function names must be unique", refusal: .invalidToolDeclaration)
            }
        }
    }

    static func isValidFunctionName(_ name: String) -> Bool {
        let bytes = name.utf8
        guard (1...64).contains(bytes.count) else { return false }
        return bytes.allSatisfy { byte in
            (48...57).contains(byte)
                || (65...90).contains(byte)
                || (97...122).contains(byte)
                || byte == 45
                || byte == 95
        }
    }

    /// The forced call's compiled declarations. Outside the compiled subset
    /// (`ForcedToolWiden`): nil on a family that forces a call without a
    /// schema grammar, a widened superset (`widened`) on one whose grammar
    /// holds it; otherwise such schemas are refused.
    private static func compileConstrainedTools(
        _ tools: [OpenAITool],
        mode: ToolConstraintMode,
        modelId: String,
        modelType: String?
    ) throws -> (compiled: [CompiledToolSchema]?, widened: Bool) {
        do {
            return (try ToolConstraintSchemaCompiler.compile(tools: tools, mode: mode), false)
        } catch let error as ToolConstraintSchemaError {
            if ForcedToolWiden.isEnabled {
                if ForcedToolWiden.applies(modelId: modelId, modelType: modelType) { return (nil, false) }
                if ForcedToolWiden.widensGrammar(modelId: modelId, modelType: modelType),
                   let widened = ForcedToolWiden.widenedTools(tools, mode: mode) {
                    return (widened, true)
                }
            }
            throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                error.localizedDescription, refusal: .unsupportedForcedToolChoice)
        }
    }

    private static func forcingInstruction(
        _ instruction: String,
        in messages: [OpenAIChatMessage],
        appends: Bool
    ) -> [OpenAIChatMessage] {
        if appends { return MuseGlimmerReferencePrompt.forcingInstruction(instruction, in: messages) }
        var messages = addingInstruction(instruction, to: messages)
        guard let userIndex = messages.lastIndex(where: { $0.role == .user }) else {
            return messages
        }
        appendInstruction(instruction, to: &messages[userIndex])
        return messages
    }

    private static func appendingToLastUser(
        _ instruction: String,
        in messages: [OpenAIChatMessage]
    ) -> [OpenAIChatMessage] {
        var messages = messages
        guard let userIndex = messages.lastIndex(where: { $0.role == .user }) else {
            return addingInstruction(instruction, to: messages)
        }
        appendInstruction(instruction, to: &messages[userIndex])
        return messages
    }

    private static func addingInstruction(
        _ instruction: String,
        to messages: [OpenAIChatMessage]
    ) -> [OpenAIChatMessage] {
        var messages = messages
        if messages.first?.role == .system {
            appendInstruction(instruction, to: &messages[0])
        } else {
            messages.insert(
                OpenAIChatMessage(role: .system, content: .text(instruction)),
                at: 0)
        }
        return messages
    }

    private static func appendInstruction(_ instruction: String, to message: inout OpenAIChatMessage) {
        switch message.content {
        case .text(let content):
            message.content = .text(content + "\n\n" + instruction)
        case .parts(var parts):
            parts.append(.text(instruction))
            message.content = .parts(parts)
        case .null:
            message.content = .text(instruction)
        }
    }
}
