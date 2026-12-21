import Foundation
import ProviderCoreFoundation

extension ChatTemplateControls: Decodable {
    private enum CodingKeys: String, CodingKey {
        case reasoningEffort = "reasoning_effort"
        case enableThinking = "enable_thinking"
        case preserveThinking = "preserve_thinking"
        case clearThinking = "clear_thinking"
        case kwargs = "chat_template_kwargs"
        case promptDate = "_darkbloom_prompt_date"
        case templateJSON = "_darkbloom_template_json"
        case reasoning
        case stream
        case includeReasoning = "include_reasoning"
        case logprobs
        case messages
    }

    /// A message's role alone; every other field is decoded elsewhere.
    private struct MessageRole: Decodable {
        let role: String?

        private enum Keys: String, CodingKey { case role }

        init(from decoder: any Decoder) {
            role = try? decoder.container(keyedBy: Keys.self).decode(String.self, forKey: .role)
        }
    }

    private enum ReasoningKeys: String, CodingKey {
        case maxTokens = "max_tokens"
        case exclude
    }

    /// Decode each optional extension independently: malformed values are
    /// ignored without losing valid siblings. The top-level thinking flag wins
    /// over its kwargs alias; nested `reasoning.enabled` is applied later.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let effort = (try? values.decode(String.self, forKey: .reasoningEffort))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let topLevel = try? values.decode(Bool.self, forKey: .enableThinking)
        let kwargs = try? values.nestedContainer(keyedBy: CodingKeys.self, forKey: .kwargs)
        let alias = try? kwargs?.decode(Bool.self, forKey: .enableThinking)
        let clearThinking = (try? values.decode(Bool.self, forKey: .clearThinking))
            ?? (try? kwargs?.decode(Bool.self, forKey: .clearThinking))
        // What counts as a budget follows JSONDecoder's Int semantics: 2048.0
        // and 1e3 do; 2.5, "2048" and out-of-range numbers do not. The
        // coordinator prompt sidecar mirrors these semantics exactly.
        let reasoning = try? values.nestedContainer(keyedBy: ReasoningKeys.self, forKey: .reasoning)
        let budget = (try? reasoning?.decode(Int.self, forKey: .maxTokens)).flatMap { $0 > 0 ? $0 : nil }
        self.init(
            reasoningEffort: effort?.isEmpty == false ? effort : nil,
            enableThinking: topLevel ?? alias,
            preserveThinking: try? values.decode(Bool.self, forKey: .preserveThinking),
            clearThinking: clearThinking,
            promptDate: (try? values.decode(String.self, forKey: .promptDate)).flatMap(PromptRenderDate.init),
            reasoningBudgetTokens: budget)
        rawMiMoControls = MiMoV26RawControlEvidence.capture(from: decoder, surface: .chat)
        rawMiMoTools = MiMoV26ToolEvidence(from: decoder)
        rawGLM5Controls = GLM5NextPromptPolicy.RawControls.capture(from: decoder)
        rawFlintControls = FlintRequestPolicy.RawControls.capture(from: decoder)
        // Only a JSON boolean declines: `reasoning.exclude: true` or
        // `include_reasoning: false`.
        declinesReasoning = (try? reasoning?.decode(Bool.self, forKey: .exclude)) == true
            || (try? values.decode(Bool.self, forKey: .includeReasoning)) == false
        templateJSON.requested =
            (try? values.decode(String.self, forKey: .templateJSON)) == TemplateJSONOrder.transformers
        clientStreams = (try? values.decode(Bool.self, forKey: .stream)) == true
        // Only a JSON boolean true asks (`Qwen4LogprobsThinkingDefault`).
        logprobsRequested = (try? values.decode(Bool.self, forKey: .logprobs)) == true
        hasDeveloperMessage = (try? values.decode([MessageRole].self, forKey: .messages))?
            .contains { $0.role == "developer" } ?? false
    }
}

extension ChatTemplateControls {
    /// The decline as a chat body spells it: `reasoning.exclude: true` or
    /// `include_reasoning: false` (only JSON booleans).
    static func bodyDeclinesReasoning(_ decoder: any Decoder) -> Bool {
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return false }
        let reasoning = try? values.nestedContainer(keyedBy: ReasoningKeys.self, forKey: .reasoning)
        return (try? reasoning?.decode(Bool.self, forKey: .exclude)) == true
            || (try? values.decode(Bool.self, forKey: .includeReasoning)) == false
    }

    /// The controls with a Responses body's decline (`LocalResponseRequest`),
    /// read as from a chat body, so `ProviderPromptContractPipeline.declinesReasoning`
    /// sees it on `/v1/responses` too.
    func withDeclinedReasoning(from decoder: any Decoder) -> Self {
        var copy = self
        copy.declinesReasoning = Self.bodyDeclinesReasoning(decoder)
        return copy
    }
}
