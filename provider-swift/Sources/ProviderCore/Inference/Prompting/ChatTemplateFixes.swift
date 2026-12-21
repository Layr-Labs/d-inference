// Copyright © 2026 Eigen Labs.
//
// Model-specific chat-template compatibility hooks. Keep the generic Jinja
// sanitizer in `JinjaSanitization.swift`; put model-family quirks in files named
// after the model family so future fixes do not bleed across templates.

import Foundation
import MLXLMCommon
import MLXLMServer

enum CoordinatorToolNulls {
    static let environmentKey = "DARKBLOOM_COORDINATOR_TOOL_NULL_COMPAT"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }
}

extension ChatTemplateControls {
    func dropsSharedToolNulls(modelType: String?) -> Bool {
        dropToolNulls && ToolCallHistoryNullCache.rendersThroughSharedSanitizer(
            modelType: modelType, managedSuper: false)
    }
}

struct ChatTemplateFixContext: Sendable {
    let modelId: String?
    let modelType: String?

    let dropToolNulls: Bool

    init(modelId: String? = nil, modelType: String? = nil, dropToolNulls: Bool = false) {
        self.modelId = modelId
        self.modelType = modelType
        self.dropToolNulls = dropToolNulls
    }
}

enum ChatTemplateFixes {
    /// Share the native turn/tool input format without broadening Gemma's
    /// separate autoregressive grammar eligibility predicate.
    static func usesGemmaInputFormat(_ context: ChatTemplateFixContext) -> Bool {
        context.modelType == "diffusion_gemma" || Gemma4TemplateFix.applies(to: context)
    }

    static func normalizeMessages(
        _ messages: [[String: any Sendable]],
        context: ChatTemplateFixContext
    ) throws -> [[String: any Sendable]] {
        let messages = droppingClientBudgetMarkers(messages)
        if MiMoV26TemplateFix.applies(to: context) {
            return try MiMoV26TemplateFix.normalizeMessages(messages)
        }
        if context.modelType == "flint" {
            try validateGenericToolHistory(messages)
            return messages.map(FlintTemplateNormalization.object)
        }
        if MuseGlimmerTemplateFix.applies(to: context) {
            try validateGenericToolHistory(messages)
            return MuseGlimmerTemplateFix.normalizeMessages(messages)
        }
        let sanitized = sanitizeJinjaMessages(messages, dropToolNulls: context.dropToolNulls)
        var normalized = Qwen35TemplateFix.applies(to: context)
            ? Qwen35TemplateFix.normalizeMessages(sanitized)
            : sanitized
        if Inkling2PromptContract.applies(modelType: context.modelType) {
            normalized = Inkling2PromptContract.normalizeSystemMessages(normalized)
        }
        try Qwen35TemplateFix.validateUserQuery(normalized, context: context)

        if GPTOSSHarmonyTemplateFix.applies(to: context) {
            normalized = try GPTOSSHarmonyTemplateFix.normalizeMessages(normalized)
        }
        try validateGenericToolHistory(normalized)

        if usesGemmaInputFormat(context) {
            return try Gemma4TemplateFix.normalizeMessages(normalized)
        }
        return normalized
    }

    /// Typed request path used by multimodal preparation. Other model-family
    /// hooks operate on tokenizer dictionaries; Qwen's ordering repair must run
    /// earlier because the vision processor renders directly from typed messages.
    static func normalizeMessages(
        _ messages: [OpenAIChatMessage],
        context: ChatTemplateFixContext
    ) -> [OpenAIChatMessage] {
        let messages = droppingClientBudgetMarkers(messages)
        if Inkling2PromptContract.applies(modelType: context.modelType) {
            return Inkling2PromptContract.normalizeSystemMessages(messages)
        }
        guard Qwen35TemplateFix.applies(to: context) else { return messages }
        return Qwen35TemplateFix.normalizeMessages(messages)
    }

    /// Claude Code appends a `<total_tokens>N tokens left</total_tokens>` note
    /// to a system message with a new N on every request. Nothing consumes it
    /// and it shifts every later prompt token, so it is stripped before family
    /// normalization. Messages without a matched marker are untouched; only a
    /// system message left whitespace-only by a removed marker is dropped.
    private static func droppingClientBudgetMarkers(
        _ messages: [[String: any Sendable]]
    ) -> [[String: any Sendable]] {
        messages.compactMap { message in
            guard let role = message["role"] as? String,
                  role == "system" || role == "developer"
            else { return message }
            var message = message
            if let text = message["content"] as? String {
                if ClientBudgetMarkers.dropsMarkerOnlyMessage(role: role, content: text) { return nil }
                let stripped = ClientBudgetMarkers.strip(text)
                guard stripped != text else { return message }
                message["content"] = stripped
            } else if let parts = message["content"] as? [any Sendable] {
                var changed = false
                let stripped = parts.map { part -> any Sendable in
                    guard var object = part as? [String: any Sendable],
                          let type = object["type"] as? String,
                          type == "text" || type == "input_text" || type == "output_text",
                          let text = object["text"] as? String
                    else { return part }
                    let next = ClientBudgetMarkers.strip(text)
                    guard next != text else { return part }
                    object["text"] = next
                    changed = true
                    return object
                }
                if changed { message["content"] = stripped }
            }
            return message
        }
    }

    static func droppingClientBudgetMarkers(
        _ messages: [OpenAIChatMessage]
    ) -> [OpenAIChatMessage] {
        messages.compactMap { message in
            guard message.role == .system else { return message }
            var message = message
            switch message.content {
            case .text(let text):
                if ClientBudgetMarkers.dropsMarkerOnlyMessage(role: "system", content: text) { return nil }
                let stripped = ClientBudgetMarkers.strip(text)
                guard stripped != text else { return message }
                message.content = .text(stripped)
            case .parts(let parts):
                message.content = .parts(parts.map { part in
                    if case .text(let text) = part {
                        return .text(ClientBudgetMarkers.strip(text))
                    }
                    return part
                })
            case .null:
                break
            }
            return message
        }
    }

    /// Strip the marker from a decoded request before family preparation and
    /// before tool-choice or response-format instructions are assembled.
    static func droppingClientBudgetMarkers(
        _ request: OpenAIChatCompletionRequest
    ) -> OpenAIChatCompletionRequest {
        var request = request
        request.messages = droppingClientBudgetMarkers(request.messages)
        return request
    }

    /// `declared` are the caller's tool declarations as sent, before ingress
    /// normalization (`ChatTemplateControls.declaredTools`); Gemma's render
    /// reads them (`Gemma4ToolSchemaEnforcement` invariant 8).
    static func normalizeTools(
        _ tools: [[String: any Sendable]]?,
        context: ChatTemplateFixContext,
        declared: [OpenAITool]? = nil
    ) -> [[String: any Sendable]]? {
        let metadataScoped = normalizeToolMetadata(tools, context: context)
        if MiMoV26TemplateFix.applies(to: context) {
            return MiMoV26TemplateFix.normalizeTools(metadataScoped)
        }
        if context.modelType == "flint" || MuseGlimmerTemplateFix.applies(to: context) {
            // Both templates write a schema's `null` as a value.
            return metadataScoped?.map(FlintTemplateNormalization.object)
        }
        // Only sanitize the render copy. Schema validation still sees the caller's declaration.
        guard let sanitized = context.dropToolNulls ? metadataScoped?.map(sanitizeJinjaObject) : sanitizeTools(metadataScoped)
        else { return nil }
        if GPTOSSHarmonyTemplateFix.applies(to: context) {
            return GPTOSSHarmonyTemplateFix.normalizeTools(sanitized)
        }
        if usesGemmaInputFormat(context) {
            return Gemma4TemplateFix.normalizeTools(sanitized, declared: declared?.map { $0.toolSpec() })
        }
        return sanitized
    }

    /// Whether `normalizeTools` gives these tools a Gemma render type that
    /// differs from the shared normalizer's (`Gemma4ToolSchemaEnforcement`
    /// invariants 7 and 8), on the same input path.
    static func changesGemmaToolRenderType(
        _ tools: [[String: any Sendable]]?,
        context: ChatTemplateFixContext,
        declared: [OpenAITool]? = nil
    ) -> Bool {
        guard usesGemmaInputFormat(context),
            let sanitized = sanitizeTools(normalizeToolMetadata(tools, context: context))
        else { return false }
        return Gemma4ToolSchemaEnforcement.normalizeToolSpecsReportingRenderType(
            sanitized, declared: declared?.map { $0.toolSpec() }).changedRenderType
    }

    /// Native media producers preserve their own message/schema representation,
    /// but must apply the same model-scoped SDK metadata policy as text requests.
    static func normalizeToolMetadata(
        _ tools: [[String: any Sendable]]?,
        context: ChatTemplateFixContext
    ) -> [[String: any Sendable]]? {
        NemotronTemplateFilters.applies(modelType: context.modelType)
            ? tools
            : tools?.map(droppingNemotronOnlyMetadata)
    }

    /// Sanitize a chat-template `tools` array (or `nil`), dropping null /
    /// `Optional` leaves from each tool spec outside its parameter schema. `nil` in => `nil` out, so the
    /// render context still omits `tools` entirely for tool-less requests.
    static func sanitizeTools(
        _ tools: [[String: any Sendable]]?
    ) -> [[String: any Sendable]]? {
        guard let tools else { return nil }
        return tools.map(sanitizeJinjaTool)
    }

    private static func droppingNemotronOnlyMetadata(
        _ tool: [String: any Sendable]
    ) -> [String: any Sendable] {
        var tool = tool
        guard var function = tool["function"] as? [String: any Sendable] else {
            return tool
        }
        function.removeValue(forKey: "strict")
        tool["function"] = function
        return tool
    }

    static func extraEOSTokenIds(
        context: ChatTemplateFixContext,
        base: Set<Int>,
        tokenToId: (String) -> Int?
    ) -> Set<Int> {
        var ids = base
        if GPTOSSHarmonyTemplateFix.applies(to: context) {
            ids.formUnion(GPTOSSHarmonyTemplateFix.extraEOSTokenIds(tokenToId: tokenToId))
        }
        if Gemma4TemplateFix.applies(to: context) {
            ids.formUnion(Gemma4TemplateFix.extraEOSTokenIds(tokenToId: tokenToId))
        }
        if Inkling2PromptContract.applies(modelType: context.modelType) {
            ids.formUnion(Inkling2PromptContract.extraEOSTokenIds(tokenToId: tokenToId))
        }
        if MuseGlimmerTemplateFix.applies(to: context) {
            ids = MuseGlimmerTemplateFix.stopTokenIds(base: ids, tokenToId: tokenToId)
        }
        return ids
    }

    static func stopStringScope(context: ChatTemplateFixContext) -> CBv2StopStringScope? {
        if Inkling2PromptContract.applies(modelType: context.modelType) {
            return Inkling2PromptContract.answerStopScope
        }
        if MuseGlimmerTemplateFix.applies(to: context) { return MuseGlimmerTemplateFix.answerStopScope }
        return GPTOSSHarmonyTemplateFix.applies(to: context)
            ? GPTOSSHarmonyTemplateFix.finalChannelStopScope : nil
    }

    static func validateGenericToolHistory(
        _ messages: [[String: any Sendable]]
    ) throws {
        var toolResultsAllowed = false

        for message in messages {
            switch message["role"] as? String {
            case "assistant":
                guard let toolCalls = message["tool_calls"] as? [any Sendable],
                      !toolCalls.isEmpty
                else {
                    toolResultsAllowed = false
                    continue
                }
                guard firstToolCallName(toolCalls) != nil else {
                    throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                        "assistant tool_calls[0] is missing function.name", refusal: .invalidToolHistory)
                }
                toolResultsAllowed = true

            case "tool":
                guard toolResultsAllowed else {
                    throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                        "tool message has no preceding assistant tool_calls", refusal: .unmatchedToolResult)
                }

            default:
                toolResultsAllowed = false
            }
        }
    }

    private static func firstToolCallName(_ toolCalls: [any Sendable]) -> String? {
        guard let first = toolCalls.first as? [String: any Sendable] else { return nil }
        if let function = first["function"] as? [String: any Sendable],
           let name = function["name"] as? String,
           !name.isEmpty
        {
            return name
        }
        if let name = first["name"] as? String, !name.isEmpty {
            return name
        }
        return nil
    }
}
