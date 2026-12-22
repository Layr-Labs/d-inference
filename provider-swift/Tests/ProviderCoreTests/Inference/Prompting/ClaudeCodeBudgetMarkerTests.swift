import Foundation
import Jinja
import Testing
import MLXLMServer

@testable import ProviderCore

@Suite("Claude Code client budget markers")
struct ClaudeCodeBudgetMarkerTests {
    private func field(_ message: [String: any Sendable], _ key: String) -> String? {
        if case .string(let text)? = message[key] as? Jinja.Value { return text }
        return message[key] as? String
    }

    private let context = ChatTemplateFixContext(
        modelId: "DarkBloom/Qwen3.8-Flash-Next-Q4-mtp",
        modelType: "qwen3_5_moe")

    private func normalizedSystem(
        _ content: any Sendable,
        context: ChatTemplateFixContext? = nil
    ) throws -> [[String: any Sendable]] {
        let messages: [[String: any Sendable]] = [
            ["role": "system", "content": content],
            ["role": "user", "content": "hi"],
        ]
        return try ChatTemplateFixes.normalizeMessages(messages, context: context ?? self.context)
    }

    @Test("marker is stripped from system text before family normalization")
    func stripsMarkerFromSystemText() throws {
        let messages = try normalizedSystem(
            "You are Claude Code.\n\n<total_tokens>42000 tokens left</total_tokens>")
        #expect(messages.count == 2)
        #expect(messages[0]["content"] as? String == "You are Claude Code.")
    }

    @Test("marker-only system message is dropped")
    func dropsMarkerOnlySystemMessage() throws {
        let messages = try normalizedSystem(
            "\n\n<total_tokens>7 tokens left</total_tokens>")
        #expect(messages.count == 1)
        #expect(messages[0]["role"] as? String == "user")
        #expect(messages[0]["content"] as? String == "hi")
    }

    @Test("empty and whitespace-only system messages without a marker are preserved")
    func preservesEmptySystemWithoutMarker() throws {
        for content in ["", "   ", "\n\t"] {
            let messages = try normalizedSystem(content)
            #expect(messages.count == 2)
            #expect(messages[0]["role"] as? String == "system")
            #expect(messages[0]["content"] as? String == content)
        }
        let typed: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: .system, content: .text("")),
            OpenAIChatMessage(role: .system, content: .text("  ")),
            OpenAIChatMessage(role: .user, content: .text("hi")),
        ]
        let normalized = ChatTemplateFixes.normalizeMessages(
            typed, context: ChatTemplateFixContext())
        #expect(normalized.count == 3)
        #expect(normalized[0].content.text == "")
        #expect(normalized[1].content.text == "  ")
    }

    @Test("malformed markers are left unchanged")
    func leavesMalformedMarkersUnchanged() throws {
        for content in [
            "<total_tokens>5 tokens</total_tokens>",
            "<total_tokens>tokens left</total_tokens>",
            "<total_tokens>5 tokens left</total_tokens",
        ] {
            let messages = try normalizedSystem(content)
            #expect(messages.count == 2)
            #expect(messages[0]["content"] as? String == content)
        }
    }

    @Test("developer system content is stripped and marker-only content dropped")
    func stripsDeveloperContent() throws {
        let context = ChatTemplateFixContext(modelId: nil, modelType: nil)
        let messages: [[String: any Sendable]] = [
            ["role": "developer", "content": "Policy.\n<total_tokens>5 tokens left</total_tokens>"],
            ["role": "developer", "content": "<total_tokens>4 tokens left</total_tokens>"],
            ["role": "user", "content": "hi"],
        ]
        let normalized = try ChatTemplateFixes.normalizeMessages(messages, context: context)
        #expect(normalized.count == 2)
        #expect(normalized[0]["role"] as? String == "developer")
        #expect(normalized[0]["content"] as? String == "Policy.")
        #expect(normalized[1]["content"] as? String == "hi")
    }

    @Test("all markers in one string are stripped")
    func stripsMultipleMarkers() throws {
        let messages = try normalizedSystem(
            "A<total_tokens>9 tokens left</total_tokens>\n<total_tokens>8 tokens left</total_tokens>B")
        #expect(messages.count == 2)
        #expect(messages[0]["content"] as? String == "AB")
    }

    @Test("user content and non-system turns are untouched")
    func leavesUserContentUnchanged() throws {
        let messages: [[String: any Sendable]] = [
            ["role": "system", "content": "Policy."],
            ["role": "user", "content": "keep <total_tokens>5 tokens left</total_tokens>"],
        ]
        let normalized = try ChatTemplateFixes.normalizeMessages(messages, context: context)
        #expect(normalized[1]["content"] as? String
            == "keep <total_tokens>5 tokens left</total_tokens>")
    }

    @Test("strip removes at most two preceding newlines")
    func stripsAtMostTwoPrecedingNewlines() throws {
        let messages = try normalizedSystem(
            "Body\n\n\n<total_tokens>99 tokens left</total_tokens>")
        #expect(messages[0]["content"] as? String == "Body\n")
    }

    @Test("normalized prompts match across changing counter values")
    func matchesAcrossCounterValues() throws {
        let a = try normalizedSystem("Policy.\n<total_tokens>1000 tokens left</total_tokens>")
        let b = try normalizedSystem("Policy.\n<total_tokens>999 tokens left</total_tokens>")
        #expect(a.count == b.count)
        #expect(a[0]["content"] as? String == b[0]["content"] as? String)
    }

    @Test("marker is stripped from text parts in system content")
    func stripsMarkerFromTextParts() throws {
        let parts: [any Sendable] = [
            ["type": "text", "text": "Policy."] as [String: any Sendable],
            ["type": "text", "text": "<total_tokens>5 tokens left</total_tokens>"] as [String: any Sendable],
        ]
        let messages = try normalizedSystem(parts)
        #expect(messages.count == 2)
        let content = try #require(messages[0]["content"] as? [Any])
        #expect(content.count == 2)
        let first = try #require(content[0] as? [String: Any])
        let second = try #require(content[1] as? [String: Any])
        #expect(first["text"] as? String == "Policy.")
        #expect(second["text"] as? String == "")
    }

    @Test("text parts without a marker are unchanged")
    func leavesUnmarkedTextPartsUnchanged() throws {
        let parts: [any Sendable] = [
            ["type": "text", "text": "Policy."] as [String: any Sendable],
            ["type": "image_url", "image_url": ["url": "data:image/png;base64,AA"]] as [String: any Sendable],
        ]
        let messages = try normalizedSystem(parts)
        #expect(messages.count == 2)
        let content = try #require(messages[0]["content"] as? [Any])
        #expect(content.count == 2)
        let first = try #require(content[0] as? [String: Any])
        let second = try #require(content[1] as? [String: Any])
        #expect(first["text"] as? String == "Policy.")
        #expect(second["type"] as? String == "image_url")
    }

    @Test("typed normalization strips the marker and drops marker-only systems")
    func typedNormalizationStripsMarker() {
        let messages: [OpenAIChatMessage] = [
            OpenAIChatMessage(
                role: .system,
                content: .text("Policy.\n<total_tokens>5 tokens left</total_tokens>")),
            OpenAIChatMessage(
                role: .system,
                content: .text("\n<total_tokens>4 tokens left</total_tokens>")),
            OpenAIChatMessage(role: .user, content: .text("hi")),
        ]
        let normalized = ChatTemplateFixes.normalizeMessages(messages, context: context)
        #expect(normalized.count == 2)
        #expect(normalized[0].content.text == "Policy.")
        #expect(normalized[1].content.text == "hi")
    }

    @Test("markers are stripped before GLM-5.3 normalizedInput validation")
    func glmNormalizedInputStripsMarkers() throws {
        func messages(_ body: String) throws -> [[String: any Sendable]] {
            let data = Data(body.utf8)
            let request = try ProviderLoop.decodeOpenAIRequest(data, modelType: "glm5_next")
            let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "glm5_next")
            return try ProviderPromptContractPipeline.normalizedInput(
                prepared: prepared, request: request, modelType: "glm5_next",
                templateControls: ProviderLoop.extractChatTemplateControls(from: data)).messages
        }
        let marked = try messages(
            #"{"model":"fixture-glm5-not-registered","messages":[{"role":"system","content":"Policy.\n\n<total_tokens>42 tokens left</total_tokens>"},{"role":"user","content":"hi"}]}"#)
        #expect(marked.count == 2)
        #expect(field(marked[0], "content") == "Policy.")
        let markerOnly = try messages(
            #"{"model":"fixture-glm5-not-registered","messages":[{"role":"system","content":"\n\n<total_tokens>7 tokens left</total_tokens>"},{"role":"user","content":"hi"}]}"#)
        #expect(markerOnly.count == 1)
        #expect(field(markerOnly[0], "role") == "user")
        #expect(field(markerOnly[0], "content") == "hi")
        let parts = try messages(
            #"{"model":"fixture-glm5-not-registered","messages":[{"role":"system","content":[{"type":"text","text":"Policy."},{"type":"text","text":"<total_tokens>5 tokens left</total_tokens>"}]},{"role":"user","content":"hi"}]}"#)
        #expect(parts.count == 2)
        #expect(field(parts[0], "content") == "Policy.")
        let required = try messages(
            #"{"model":"fixture-glm5-not-registered","messages":[{"role":"system","content":"<total_tokens>7 tokens left</total_tokens>"},{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"probe","parameters":{"type":"object","properties":{}}}}],"tool_choice":"required"}"#)
        #expect(required.count == 2)
        let instruction = try #require(field(required[0], "content"))
        #expect(instruction.hasPrefix("Call the declared function 'probe' now."))
        #expect(!instruction.hasPrefix("\n"))
    }

    @Test("directly decoded GLM requests strip markers before tool-choice ordering")
    func directlyDecodedGLMStripsMarkersBeforeToolChoiceOrdering() throws {
        let data = Data(#"{"model":"fixture-glm5-not-registered","messages":[{"role":"system","content":"\n\n<total_tokens>7 tokens left</total_tokens>"},{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"probe","parameters":{"type":"object","properties":{}}}}],"tool_choice":"required"}"#.utf8)
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: data)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "glm5_next")
        let normalized = try ProviderPromptContractPipeline.normalizedInput(
            prepared: prepared, request: request, modelType: "glm5_next",
            templateControls: ProviderLoop.extractChatTemplateControls(from: data))
        #expect(normalized.messages.count == 2)
        let instruction = try #require(field(normalized.messages[0], "content"))
        #expect(instruction.hasPrefix("Call the declared function 'probe' now."))
        #expect(!instruction.hasPrefix("\n"))
        let user = try #require(field(normalized.messages[1], "content"))
        #expect(user.hasPrefix("hi\n\nCall the declared function 'probe' now."))
        #expect(!user.hasPrefix("\n"))
    }

    @Test("markers are stripped before tool-choice and response-format preparation")
    func stripsBeforeInstructionPreparation() throws {
        let tool = #"{"type":"function","function":{"name":"probe","parameters":{"type":"object","properties":{}}}}"#
        func prepared(_ body: String) throws -> ToolChoicePromptPolicy.Prepared {
            let data = Data(body.utf8)
            let decoded = try ProviderLoop.decodeOpenAIRequest(data)
            let formatted = try OpenAIResponseFormatSupport.preparedRequest(decoded)
            return try MultiModelBatchSchedulerEngine.servingToolPolicy(
                formatted, modelType: "qwen3_5_moe",
                controls: ProviderLoop.extractChatTemplateControls(from: data),
                allowInternalSchemaMetadata: false, glm5PairPostValidation: false)
        }
        let messages = #"{"role":"system","content":"\n\n<total_tokens>7 tokens left</total_tokens>"},{"role":"user","content":"hi"}"#
        let prefix = #"{"model":"DarkBloom/Qwen3.8-Flash-Next-Q4-mtp","messages":["# + messages
            + #"],"tools":["# + tool + #"],"tool_choice":"required""#
        let required = try prepared(prefix + "}")
        #expect(required.messages.count == 2)
        #expect(required.messages[0].role == .system)
        #expect(required.messages[0].content.text.hasPrefix("Call the declared function 'probe' now."))
        #expect(!required.messages[0].content.text.hasPrefix("\n"))
        let json = try prepared(prefix + #","response_format":{"type":"json_object"}}"#)
        #expect(json.messages.count == 2)
        #expect(json.messages[0].role == .system)
        let text = json.messages[0].content.text
        #expect(text.hasPrefix("You must respond with a single valid JSON object."))
        #expect(text.contains("\n\nCall the declared function 'probe' now."))
        #expect(!text.hasPrefix("\n"))
        #expect(json.messages[1].role == .user)
    }
}
