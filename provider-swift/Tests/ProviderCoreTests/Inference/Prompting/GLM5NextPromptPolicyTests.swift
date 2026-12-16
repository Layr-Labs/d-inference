import CryptoKit
import Foundation
import Jinja
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

@Suite("Pinned GLM5 native prompt policy")
struct GLM5NextPromptPolicyTests {
    private var fixtures: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        return root.appendingPathComponent("fixtures/prompt-contract/glm53-flash")
    }

    private struct Corpus: Decodable {
        struct Case: Decodable {
            let id: String
            let request: MLXLMCommon.JSONValue
            let expectedContext: MLXLMCommon.JSONValue
            let rendered: String
            let renderedSHA256: String
            enum CodingKeys: String, CodingKey {
                case id, request, rendered
                case expectedContext = "expected_context"
                case renderedSHA256 = "rendered_sha256"
            }
        }
        let templateSHA256: String
        let cases: [Case]
        enum CodingKeys: String, CodingKey {
            case cases
            case templateSHA256 = "template_sha256"
        }
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func requestAndControls(_ body: Data) throws -> (OpenAIChatCompletionRequest, ChatTemplateControls) {
        let request = try ProviderLoop.decodeOpenAIRequest(body, modelType: "glm5_next")
        let controls = ProviderLoop.extractChatTemplateControls(from: body)
        return (request, controls)
    }

    private func normalized(_ body: Data) throws -> ProviderPromptContractPipeline.NormalizedInput {
        let (request, controls) = try requestAndControls(body)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "glm5_next")
        return try ProviderPromptContractPipeline.normalizedInput(
            prepared: prepared, request: request, modelType: "glm5_next", templateControls: controls)
    }

    /// The same normalization after a direct `JSONDecoder` request decode,
    /// without `ProviderLoop.decodeOpenAIRequest`'s ingress marker strip.
    private func directlyDecodedInput(_ body: Data) throws -> ProviderPromptContractPipeline.NormalizedInput {
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: body)
        let controls = ProviderLoop.extractChatTemplateControls(from: body)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "glm5_next")
        return try ProviderPromptContractPipeline.normalizedInput(
            prepared: prepared, request: request, modelType: "glm5_next", templateControls: controls)
    }

    /// Official upstream template: the golden rendering authority, never a
    /// loadable identity under the pinned Swift-Jinja.
    private static let officialTemplateSHA256 = "0c4099f3382d6c92700dfb99725025360966fd73032f0ecf32377c0d9e6309c5"

    /// The shipped template exactly as the serving tokenizer compiles it.
    private func shippedTemplate() throws -> Template {
        let source = try Data(contentsOf: fixtures.appendingPathComponent("eigenlabs-chat_template.jinja"))
        #expect(source.count == 10_954)
        #expect(sha(source) == GLM5NextPromptPolicy.templateSHA256)
        let text = String(decoding: source, as: UTF8.self)
        let served = NemotronTemplateFilters.bindingFilters(
            in: normalizeSwiftJinjaTemplate(text), modelType: "glm5_next")
        #expect(served == text)
        return try Template(served, with: .init(lstripBlocks: true, trimBlocks: true))
    }

    @Test func shippedTemplateIsTheOfficialSourceWithSubscriptAccessOnly() throws {
        let official = try String(
            contentsOf: fixtures.appendingPathComponent("chat_template.jinja"), encoding: .utf8)
        let shipped = try String(
            contentsOf: fixtures.appendingPathComponent("eigenlabs-chat_template.jinja"), encoding: .utf8)
        #expect(official.utf8.count == 10_950)
        #expect(sha(Data(official.utf8)) == Self.officialTemplateSHA256)
        #expect(official.components(separatedBy: ".0.").count == 5)
        #expect(official.replacingOccurrences(of: ".0.", with: "[0].") == shipped)
        // Why the official identity is not accepted: the pinned renderer
        // rejects numeric attribute access at parse time.
        #expect(throws: (any Error).self) {
            try Template(official, with: .init(lstripBlocks: true, trimBlocks: true))
        }
    }

    private func goldens() throws -> Corpus {
        try JSONDecoder().decode(Corpus.self,
            from: Data(contentsOf: fixtures.appendingPathComponent("goldens.json")))
    }

    /// The coordinator-path and local-HTTP normalizations of one request body.
    private func remoteAndLocalInputs(_ body: Data) throws -> [ProviderPromptContractPipeline.NormalizedInput] {
        let local = try JSONDecoder().decode(LocalChatRequest.self, from: body)
        let localInput = try ProviderPromptContractPipeline.normalizedInput(
            prepared: ToolChoicePromptPolicy.prepare(local.request, modelType: "glm5_next"),
            request: local.request, modelType: "glm5_next", templateControls: local.templateControls)
        return [try normalized(body), localInput]
    }

    private func render(_ input: ProviderPromptContractPipeline.NormalizedInput, with template: Template) throws -> String {
        var values: [String: Jinja.Value] = [
            "messages": try .init(any: input.messages),
            "add_generation_prompt": .boolean(true),
        ]
        if let tools = input.tools { values["tools"] = try .init(any: tools) }
        for (key, value) in input.additionalContext ?? [:] {
            values[key] = try .init(any: value)
        }
        return try template.render(values)
    }

    @Test func shippedTemplateAndFullPolicyRendersMatchOfficialGoldens() throws {
        let corpus = try goldens()
        #expect(corpus.templateSHA256 == Self.officialTemplateSHA256)
        #expect(corpus.cases.count == 7)
        let template = try shippedTemplate()
        for fixture in corpus.cases {
            for input in try remoteAndLocalInputs(JSONEncoder().encode(fixture.request)) {
                let context = MLXLMCommon.JSONValue.object(
                    (input.additionalContext ?? [:]).mapValues { .from($0) })
                #expect(context == fixture.expectedContext)
                let rendered = try render(input, with: template)
                #expect(Data(rendered.utf8) == Data(fixture.rendered.utf8), "\(fixture.id)")
                #expect(sha(Data(rendered.utf8)) == fixture.renderedSHA256, "\(fixture.id)")
                #expect(ReasoningPromptProbe.streamingPrefix(forPromptTail: rendered) == "<think>")
            }
        }
    }

    /// OpenRouter's unified reasoning object and the template-kwargs switches,
    /// in the values that keep reasoning on and visible. The template always
    /// reasons, so each must leave every golden render byte-identical.
    private static var noOpReasoningControls: [[String: Any]] { [
        ["reasoning": ["enabled": true]],
        ["reasoning": ["exclude": false]],
        ["include_reasoning": true],
        ["enable_thinking": true],
        ["chat_template_kwargs": ["enable_thinking": true]],
        ["chat_template_kwargs": ["thinking": true]],
        ["thinking": ["type": "enabled"]],
        ["thinking": true],
        ["include_reasoning": NSNull(), "thinking": NSNull()],
        ["reasoning": ["enabled": true, "max_tokens": NSNull(), "exclude": NSNull(), "summary": "auto"]],
        ["reasoning": ["context": "auto", "mode": "standard"]],
        ["reasoning": ["enabled": true, "context": NSNull(), "mode": NSNull()]],
        ["reasoning": ["enabled": true, "exclude": false], "include_reasoning": true,
         "enable_thinking": true, "chat_template_kwargs": ["thinking": true, "enable_thinking": true]],
    ] }

    /// Merge controls into a request, extending rather than replacing an
    /// existing `reasoning` or `chat_template_kwargs` object.
    private func adding(_ controls: [String: Any], to request: MLXLMCommon.JSONValue) throws -> Data {
        var body = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        for (key, value) in controls {
            if let nested = value as? [String: Any], let existing = body[key] as? [String: Any] {
                body[key] = existing.merging(nested) { _, added in added }
            } else {
                body[key] = value
            }
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    @Test func openRouterReasoningSwitchesAreNoOpsThatLeaveEveryGoldenRenderUnchanged() throws {
        let template = try shippedTemplate()
        for fixture in try goldens().cases {
            for controls in Self.noOpReasoningControls {
                let body = try adding(controls, to: fixture.request)
                let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: body)
                #expect(
                    !evidence.invalid && !evidence.disablesThinking && !evidence.excludesReasoning,
                    "\(fixture.id) \(controls)")
                #expect(evidence.refusalReason == nil, "\(fixture.id) \(controls)")
                for input in try remoteAndLocalInputs(body) {
                    let context = MLXLMCommon.JSONValue.object(
                        (input.additionalContext ?? [:]).mapValues { .from($0) })
                    #expect(context == fixture.expectedContext, "\(fixture.id) \(controls)")
                    #expect(try render(input, with: template) == fixture.rendered, "\(fixture.id) \(controls)")
                }
            }
        }
    }

    /// OpenRouter's `reasoning.context` spells the template's `clear_thinking`:
    /// `current_turn` keeps only the reasoning returned after the last user
    /// turn, `all_turns` every turn's. With each golden's `clear_thinking`
    /// spellings replaced by the equivalent context, every golden, the
    /// cleared and current-turn ones included, renders byte for byte.
    @Test func reasoningContextRendersEveryGoldenLikeItsClearThinkingSpelling() throws {
        let template = try shippedTemplate()
        for fixture in try goldens().cases {
            guard case .object(let expected) = fixture.expectedContext else {
                Issue.record("\(fixture.id) has no expected context object")
                continue
            }
            var body = try #require(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(fixture.request)) as? [String: Any])
            body.removeValue(forKey: "clear_thinking")
            if var kwargs = body["chat_template_kwargs"] as? [String: Any] {
                kwargs.removeValue(forKey: "clear_thinking")
                body["chat_template_kwargs"] = kwargs
            }
            var reasoning = body["reasoning"] as? [String: Any] ?? [:]
            reasoning["context"] = expected["clear_thinking"] == .bool(true) ? "current_turn" : "all_turns"
            body["reasoning"] = reasoning
            for input in try remoteAndLocalInputs(JSONSerialization.data(withJSONObject: body)) {
                let context = MLXLMCommon.JSONValue.object(
                    (input.additionalContext ?? [:]).mapValues { .from($0) })
                #expect(context == fixture.expectedContext, "\(fixture.id)")
                #expect(try render(input, with: template) == fixture.rendered, "\(fixture.id)")
            }
        }
    }

    /// A `reasoning.context` that disagrees with the effective `clear_thinking`
    /// is refused on both paths, never reconciled; one that agrees, or `auto`,
    /// leaves the explicit value in place.
    @Test func reasoningContextContradictingClearThinkingIsRefused() throws {
        let contradictions: [[String: Any]] = [
            ["reasoning": ["context": "current_turn"], "clear_thinking": false],
            ["reasoning": ["context": "all_turns"], "chat_template_kwargs": ["clear_thinking": true]],
            ["reasoning": ["context": "all_turns"], "thinking": ["type": "enabled", "clear_thinking": true]],
        ]
        for controls in contradictions {
            let body = try body(controls)
            let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: body)
            #expect(!evidence.invalid, "\(controls)")
            #expect(throws: (any Error).self) { try evidence.validate() }
            #expect(evidence.refusalReason == .contradictoryReasoningControls, "\(controls)")
            #expect(throws: (any Error).self) { try ProviderLoop.decodeOpenAIRequest(body, modelType: "glm5_next") }
            let local = try JSONDecoder().decode(LocalChatRequest.self, from: body)
            #expect(throws: (any Error).self) {
                try ProviderPromptContractPipeline.normalizedInput(
                    prepared: ToolChoicePromptPolicy.prepare(local.request, modelType: "glm5_next"),
                    request: local.request, modelType: "glm5_next", templateControls: local.templateControls)
            }
        }
        let consistent: [([String: Any], Bool)] = [
            (["reasoning": ["context": "current_turn"]], true),
            (["reasoning": ["context": "current_turn"], "clear_thinking": true], true),
            (["reasoning": ["context": "all_turns"], "chat_template_kwargs": ["clear_thinking": false]], false),
            (["reasoning": ["context": "auto"], "clear_thinking": true], true),
            (["reasoning": ["context": "current_turn", "enabled": false]], true),
        ]
        for (controls, clears) in consistent {
            for input in try remoteAndLocalInputs(body(controls)) {
                #expect(input.additionalContext?["clear_thinking"] as? Bool == clears, "\(controls)")
            }
        }
    }

    @Test func reasoningBudgetSelectsTheNearestEffortAndAnyExplicitEffortWins() throws {
        func effort(_ controls: [String: Any]) throws -> String? {
            var body: [String: Any] = ["model": "m", "messages": [["role": "user", "content": "Hi"]]]
            body.merge(controls) { _, added in added }
            let inputs = try remoteAndLocalInputs(JSONSerialization.data(withJSONObject: body))
            let efforts = inputs.map { $0.additionalContext?["reasoning_effort"] as? String }
            #expect(Set(efforts).count == 1, "\(controls)")
            return efforts[0]
        }
        for (budget, expected) in [(1, "low"), (1024, "low"), (1025, "high"), (8192, "high"),
            (8193, "max"), (Int.max, "max")] {
            #expect(try effort(["reasoning": ["max_tokens": budget]]) == expected, "\(budget)")
        }
        #expect(try effort(["reasoning": ["max_tokens": 100, "effort": "max"]]) == "max")
        #expect(try effort(["reasoning": ["max_tokens": 100_000], "reasoning_effort": "minimal"]) == "low")
        #expect(try effort(["reasoning": ["max_tokens": 100_000],
            "chat_template_kwargs": ["reasoning_effort": "medium"]]) == "high")
        #expect(try effort(["reasoning": ["max_tokens": 2048, "enabled": true, "exclude": false]]) == "high")
    }

    /// Every thinking-off spelling. Each adds `enable_thinking: false`, which
    /// `GLM5NextThinkingTokenizer` turns into a closed `<think></think>`.
    private static var thinkingOffControls: [[String: Any]] { [
        ["reasoning": ["enabled": false]],
        ["reasoning": ["effort": "none"]],
        ["reasoning_effort": "none"],
        ["reasoning_effort": "off"],
        ["enable_thinking": false],
        ["chat_template_kwargs": ["enable_thinking": false]],
        ["chat_template_kwargs": ["thinking": false]],
        ["chat_template_kwargs": ["reasoning_effort": "none"]],
        ["thinking": ["type": "disabled"]],
        ["thinking": false],
        ["reasoning": ["enabled": false, "exclude": false], "enable_thinking": false,
         "include_reasoning": true, "chat_template_kwargs": ["thinking": false]],
    ] }

    /// Hidden reasoning, each beside the same controls without the exclusion
    /// and whether thinking stays on.
    private static var reasoningExclusionControls:
        [(excluded: [String: Any], visible: [String: Any], thinking: Bool)] { [
        (["reasoning": ["exclude": true]], [:], true),
        (["include_reasoning": false], [:], true),
        (["reasoning": ["effort": "high", "exclude": true]], ["reasoning": ["effort": "high"]], true),
        (["reasoning": ["enabled": false, "exclude": true]], ["reasoning": ["enabled": false]], false),
        (["thinking": ["type": "enabled", "budget_tokens": 2048, "display": "omitted"]],
         ["thinking": ["type": "enabled", "budget_tokens": 2048]], true),
    ] }

    /// Thinking-off beside a thinking-on switch, effort level or budget.
    private static var contradictoryThinkingControls: [[String: Any]] { [
        ["reasoning": ["effort": "off", "max_tokens": 1024]],
        ["reasoning": ["effort": "high"], "enable_thinking": false],
        ["reasoning": ["effort": "none"], "reasoning_effort": "high"],
        ["reasoning": ["enabled": true], "chat_template_kwargs": ["thinking": false]],
        ["enable_thinking": true, "chat_template_kwargs": ["enable_thinking": false]],
        ["thinking": ["type": "disabled"], "reasoning": ["effort": "high"]],
        ["thinking": ["type": "enabled"], "reasoning_effort": "none"],
    ] }

    private func body(_ controls: [String: Any]) throws -> Data {
        var object: [String: Any] = ["model": "m", "messages": [["role": "user", "content": "Hi"]]]
        object.merge(controls) { _, added in added }
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test func everyThinkingOffSpellingClosesThinkingOnBothPaths() throws {
        for controls in Self.thinkingOffControls {
            let body = try body(controls)
            let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: body)
            #expect(!evidence.invalid && evidence.disablesThinking && !evidence.requestsThinking, "\(controls)")
            #expect(evidence.refusalReason == nil, "\(controls)")
            _ = try ProviderLoop.decodeOpenAIRequest(body, modelType: "glm5_next")
            for input in try remoteAndLocalInputs(body) {
                #expect(input.additionalContext?["enable_thinking"] as? Bool == false, "\(controls)")
                #expect(input.additionalContext?["reasoning_effort"] as? String == "max", "\(controls)")
                #expect(input.additionalContext?["clear_thinking"] as? Bool == false, "\(controls)")
            }
        }
        // Typed controls without raw evidence (the Responses translation and
        // direct callers) reach the same context.
        let request = OpenAIChatCompletionRequest(model: "m", messages: [])
        let typed: [(OpenAIChatCompletionRequest, ChatTemplateControls)] = [
            (request, .init(enableThinking: false)), (request, .init(reasoningEffort: "none")),
            (request, .init(reasoningEffort: "off")),
            (.init(model: "m", messages: [], reasoning: .init(enabled: false)), .init()),
            (.init(model: "m", messages: [], reasoning: .init(effort: "none")), .init()),
        ]
        for (request, controls) in typed {
            let context = try GLM5NextPromptPolicy.additionalContext(request: request, controls: controls)
            #expect(context["enable_thinking"] as? Bool == false)
        }
        // Thinking on, the default, renders exactly as before.
        let context = try GLM5NextPromptPolicy.additionalContext(request: request, controls: .init())
        #expect(context["enable_thinking"] == nil)
    }

    /// OpenRouter's hidden reasoning is served: the prompt is the one the same
    /// request renders without the exclusion, and only the response withholds
    /// the reasoning (`MultiModelBatchSchedulerEngine`).
    @Test func reasoningExclusionIsServedWithTheUnchangedPromptOnBothPaths() throws {
        let template = try shippedTemplate()
        for (excluded, visible, thinking) in Self.reasoningExclusionControls {
            let body = try body(excluded)
            let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: body)
            #expect(!evidence.invalid && evidence.excludesReasoning, "\(excluded)")
            #expect(evidence.refusalReason == nil, "\(excluded)")
            try evidence.validate()
            _ = try ProviderLoop.decodeOpenAIRequest(body, modelType: "glm5_next")
            let rendered = try remoteAndLocalInputs(body).map { try render($0, with: template) }
            let expected = try remoteAndLocalInputs(try self.body(visible)).map { try render($0, with: template) }
            #expect(rendered == expected, "\(excluded)")
            let local = try JSONDecoder().decode(LocalChatRequest.self, from: body)
            #expect(GLM5NextPromptPolicy.withholdsReasoning(local.templateControls, modelType: "glm5_next"))
            #expect(ProviderPromptContractPipeline.withholdsReasoning(
                local.request, controls: local.templateControls, modelType: "glm5_next"))
            // Thinking-off generates no reasoning to withhold.
            #expect(GLM5NextPromptPolicy.thinkingEnabled(request: local.request, controls: local.templateControls)
                == thinking, "\(excluded)")
            // Other families keep their own handling of the same bodies.
            try ProviderPromptContractPipeline.validateNativeControls(local.templateControls, modelType: "llama")
            #expect(!GLM5NextPromptPolicy.withholdsReasoning(local.templateControls, modelType: "llama"))
        }
        let visible = try JSONDecoder().decode(LocalChatRequest.self, from: try body(["include_reasoning": true]))
        #expect(!GLM5NextPromptPolicy.withholdsReasoning(visible.templateControls, modelType: "glm5_next"))
    }

    @Test func thinkingContradictionsAreRefusedOnBothPaths() throws {
        for controls in Self.contradictoryThinkingControls {
            let body = try body(controls)
            let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: body)
            #expect(evidence.disablesThinking && evidence.requestsThinking, "\(controls)")
            #expect(throws: (any Error).self) { try evidence.validate() }
            #expect(evidence.refusalReason == .contradictoryReasoningControls, "\(controls)")
            let local = try JSONDecoder().decode(LocalChatRequest.self, from: body)
            #expect(throws: (any Error).self) {
                try ProviderPromptContractPipeline.normalizedInput(
                    prepared: ToolChoicePromptPolicy.prepare(local.request, modelType: "glm5_next"),
                    request: local.request, modelType: "glm5_next", templateControls: local.templateControls)
            }
        }
        let request = OpenAIChatCompletionRequest(model: "m", messages: [], reasoning: .init(effort: "high"))
        #expect(throws: (any Error).self) {
            try GLM5NextPromptPolicy.additionalContext(request: request, controls: .init(enableThinking: false))
        }
        // A malformed sibling remains the generic refusal.
        let malformed = Data(#"{"model":"m","messages":[],"reasoning":{"enabled":false,"mode":"pro"}}"#.utf8)
        let malformedEvidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: malformed)
        #expect(malformedEvidence.invalid && malformedEvidence.refusalReason == .unsupportedReasoningControl)
    }

    @Test func thinkingTokenizerClosesOnlyAnOpenGenerationPromptWhenThinkingIsOff() throws {
        let tokenizer = try GLM5NextThinkingTokenizer(base: ThinkFixtureTokenizer())
        let messages: [[String: any Sendable]] = [["role": "user", "content": "Hi"]]
        let open = ThinkFixtureTokenizer.prompt
        #expect(try tokenizer.applyChatTemplate(messages: messages, tools: nil, additionalContext: nil) == open)
        #expect(try tokenizer.applyChatTemplate(
            messages: messages, tools: nil, additionalContext: ["reasoning_effort": "max"]) == open)
        #expect(try tokenizer.applyChatTemplate(
            messages: messages, tools: nil, additionalContext: ["enable_thinking": false])
            == open + [ThinkFixtureTokenizer.close])
        #expect(try tokenizer.applyChatTemplate(
            messages: messages, chatTemplate: "t", tools: nil, additionalContext: ["enable_thinking": false])
            == open + [ThinkFixtureTokenizer.close])
        var unopened = ThinkFixtureTokenizer()
        unopened.rendered = [1, 2]
        #expect(throws: GLM5NextThinkingTokenizer.Failure.generationPromptNotOpen) {
            try GLM5NextThinkingTokenizer(base: unopened).applyChatTemplate(
                messages: messages, tools: nil, additionalContext: ["enable_thinking": false])
        }
        var missing = ThinkFixtureTokenizer()
        missing.hasThinkTokens = false
        #expect(throws: GLM5NextThinkingTokenizer.Failure.missingThinkTokens) {
            try GLM5NextThinkingTokenizer(base: missing)
        }
        #expect(tokenizer.decode(tokenIds: [ThinkFixtureTokenizer.open, ThinkFixtureTokenizer.close],
            skipSpecialTokens: false) == "<think></think>")
    }

    /// The shipped template's generation prompt ends with the open block that
    /// thinking-off closes.
    @Test func shippedTemplateGenerationPromptEndsWithAnOpenThinkBlock() throws {
        let template = try shippedTemplate()
        let input = try remoteAndLocalInputs(try body(["enable_thinking": false]))[0]
        let rendered = try render(input, with: template)
        #expect(rendered.hasSuffix("<|assistant|><think>"))
        #expect(ReasoningPromptProbe.streamingPrefix(forPromptTail: rendered + "</think>") == "<think></think>")
    }

    /// The coordinator's Anthropic Messages lowering forwards Anthropic's
    /// `thinking` object unchanged, and OpenAI documents `reasoning_effort` as
    /// nullable. Both select the same render as their unified spellings;
    /// `thinking.budget_tokens` yields to `reasoning.max_tokens` and to any
    /// effort alias.
    @Test func anthropicThinkingAndNullReasoningEffortRenderLikeTheirUnifiedSpellings() throws {
        let template = try shippedTemplate()
        let pairs: [(sent: [String: Any], unified: [String: Any])] = [
            (["thinking": ["type": "enabled", "budget_tokens": 1024]], ["reasoning": ["max_tokens": 1024]]),
            (["thinking": ["type": "enabled", "budget_tokens": 31999]], ["reasoning": ["max_tokens": 31999]]),
            (["thinking": ["type": "adaptive"]], ["reasoning": ["enabled": true]]),
            (["thinking": ["type": "enabled", "budget_tokens": 4096, "display": "summarized"]],
             ["reasoning": ["max_tokens": 4096]]),
            (["reasoning_effort": NSNull()], [:]),
            (["reasoning_effort": NSNull(), "reasoning": ["effort": "low"]], ["reasoning": ["effort": "low"]]),
            (["thinking": ["budget_tokens": 1024], "reasoning": ["max_tokens": 100_000]],
             ["reasoning": ["max_tokens": 100_000]]),
            (["thinking": ["type": "enabled", "budget_tokens": 100_000], "reasoning_effort": "minimal"],
             ["reasoning_effort": "minimal"]),
        ]
        for (sent, unified) in pairs {
            let body = try body(sent)
            let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: body)
            #expect(!evidence.invalid && !evidence.excludesReasoning, "\(sent)")
            #expect(evidence.refusalReason == nil, "\(sent)")
            try evidence.validate()
            let rendered = try remoteAndLocalInputs(body).map { try render($0, with: template) }
            let expected = try remoteAndLocalInputs(try self.body(unified)).map { try render($0, with: template) }
            #expect(rendered == expected, "\(sent)")
        }
        // The budget picks the nearest rendered effort, as reasoning.max_tokens does.
        let budget = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self,
            from: try body(["thinking": ["type": "enabled", "budget_tokens": 1024]]))
        #expect(budget.effort == .low && budget.requestsThinking)
    }

    @Test func additionalEffortAndImageMarkerGoldensMatchOfficial() throws {
        let corpus = try JSONDecoder().decode(Corpus.self,
            from: Data(contentsOf: fixtures.appendingPathComponent("additional-goldens.json")))
        #expect(corpus.templateSHA256 == Self.officialTemplateSHA256)
        #expect(Set(corpus.cases.map(\.id)) == ["minimal", "medium", "xhigh", "image"])
        let template = try shippedTemplate()
        for fixture in corpus.cases {
            let body = try JSONEncoder().encode(fixture.request)
            var values: [String: Jinja.Value] = ["add_generation_prompt": .boolean(true)]
            if fixture.id == "image" {
                // Renderer-only marker evidence: no image fetch or native owner.
                // The text-only ingress must continue refusing this request.
                #expect(throws: (any Error).self) { try normalized(body) }
                let request = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                values["messages"] = try .init(any: try #require(request["messages"]))
                values["reasoning_effort"] = .string("max")
                values["clear_thinking"] = .boolean(false)
            } else {
                let input = try normalized(body)
                #expect(MLXLMCommon.JSONValue.object((input.additionalContext ?? [:]).mapValues { .from($0) })
                    == fixture.expectedContext)
                values["messages"] = try .init(any: input.messages)
                for (key, value) in input.additionalContext ?? [:] { values[key] = try .init(any: value) }
            }
            let rendered = try template.render(values)
            #expect(Data(rendered.utf8) == Data(fixture.rendered.utf8), "\(fixture.id)")
            #expect(sha(Data(rendered.utf8)) == fixture.renderedSHA256, "\(fixture.id)")
        }
    }

    /// The goldens hold only string tool results. These list-shaped results
    /// reach all four rewritten `[0]` accesses; the expected bytes are the
    /// official template's Jinja2 3.1.6 render of each shape.
    @Test func shippedTemplateRendersRewrittenToolResultBranchesLikeOfficial() throws {
        let template = try shippedTemplate()
        let call: [String: any Sendable] = [
            "role": "assistant", "content": "",
            "tool_calls": [[
                "id": "c1", "type": "function",
                "function": ["name": "lookup", "arguments": ["q": "x"] as [String: any Sendable]]
                    as [String: any Sendable],
            ] as [String: any Sendable]],
        ]
        let parts: [[String: any Sendable]] = [["type": "text", "text": "R"]]
        let results: [String: [String: any Sendable]] = [
            "text parts": ["role": "tool", "tool_call_id": "c1", "content": parts],
            "ordered outputs": [
                "role": "tool", "content": [["tool_call_id": "c1", "output": parts] as [String: any Sendable]],
            ],
            "unordered outputs": ["role": "tool", "content": [["output": parts] as [String: any Sendable]]],
        ]
        for (name, result) in results {
            let messages: [[String: any Sendable]] = [["role": "user", "content": "go"], call, result]
            let rendered = try template.render([
                "messages": try .init(any: messages), "add_generation_prompt": .boolean(true),
            ])
            #expect(rendered == "[gMASK]<sop><|system|>Reasoning Effort: Max<|user|>go<|assistant|><think></think><tool_call>lookup<arg_key>q</arg_key><arg_value>x</arg_value></tool_call><|observation|><tool_response>R</tool_response><|assistant|><think>", "\(name)")
        }
    }

    @Test func exactFamilySelectionDoesNotFollowUserModelNames() {
        for type in ["glm5_next", "glm5_next_text", "glm5_next_mtp"] {
            #expect(GLM5NextPromptPolicy.applies(modelType: type))
        }
        for type: String? in [nil, "glm5", "glm4", "glm5_next_vision", "GLM5_NEXT", " glm5_next"] {
            #expect(!GLM5NextPromptPolicy.applies(modelType: type))
        }
    }

    @Test func effortAndClearThinkingHaveDistinctSemantics() throws {
        let request = OpenAIChatCompletionRequest(model: "not-registered", messages: [])
        for effort in ["low", "high", "max"] {
            for clear in [false, true] {
                let context = try GLM5NextPromptPolicy.additionalContext(request: request,
                    controls: .init(reasoningEffort: effort, clearThinking: clear))
                #expect(context["reasoning_effort"] as? String == effort)
                #expect(context["clear_thinking"] as? Bool == clear)
                #expect(context["enable_thinking"] == nil)
                #expect(context["preserve_thinking"] == nil)
            }
        }
        // OpenAI effort names map to the nearest level the template renders.
        for (requested, rendered) in [("minimal", "low"), ("medium", "high"), ("xhigh", "max")] {
            let context = try GLM5NextPromptPolicy.additionalContext(request: request,
                controls: .init(reasoningEffort: requested))
            #expect(context["reasoning_effort"] as? String == rendered)
        }
        let nested = OpenAIChatCompletionRequest(model: "not-registered", messages: [],
            reasoning: .init(effort: "medium"))
        #expect(try GLM5NextPromptPolicy.additionalContext(request: nested, controls: .init())[
            "reasoning_effort"] as? String == "high")
        // `none`/`off` turn thinking off (`everyThinkingOffSpellingClosesThinkingOnBothPaths`).
        for effort in ["0", "MEDIUM", "LOW", " low", ""] {
            #expect(throws: (any Error).self) {
                try GLM5NextPromptPolicy.additionalContext(request: request,
                    controls: .init(reasoningEffort: effort))
            }
        }
        // Enabling thinking is the template's only mode, so it is a no-op.
        let enabled = try GLM5NextPromptPolicy.additionalContext(request: request,
            controls: .init(enableThinking: true))
        #expect(enabled["reasoning_effort"] as? String == "max")
        #expect(enabled["enable_thinking"] == nil)
        let nestedEnabled = OpenAIChatCompletionRequest(model: "not-registered", messages: [],
            reasoning: .init(enabled: true, effort: "low"))
        #expect(try GLM5NextPromptPolicy.additionalContext(request: nestedEnabled, controls: .init())[
            "reasoning_effort"] as? String == "low")
        #expect(throws: (any Error).self) {
            try GLM5NextPromptPolicy.additionalContext(request: request,
                controls: .init(preserveThinking: false))
        }
    }

    @Test func malformedAndShadowedRawControlsFailClosed() throws {
        let controls: [[String: Any]] = [
            ["reasoning_effort": false], ["reasoning_effort": "None"],
            ["reasoning_effort": " none"], ["reasoning_effort": "0"],
            ["clear_thinking": NSNull()], ["clear_thinking": 0], ["clear_thinking": "false"],
            ["enable_thinking": NSNull()], ["enable_thinking": 1], ["enable_thinking": "true"],
            ["include_reasoning": "true"], ["include_reasoning": 0],
            ["preserve_thinking": true], ["preserve_thinking": NSNull()],
            ["thinking": "enabled"], ["thinking": 1], ["thinking": ["type": "auto"]],
            ["thinking": ["type": "enabled", "budget_tokens": 0]],
            ["thinking": ["type": "enabled", "budget_tokens": "1024"]],
            ["thinking": ["type": "enabled", "display": "full"]], ["thinking": ["type": NSNull()]],
            ["thinking": ["type": "enabled", "clear_thinking": "false"]],
            ["reasoning": true], ["reasoning": ["enabled": 1]], ["reasoning": ["exclude": "false"]],
            ["reasoning": ["max_tokens": 0]], ["reasoning": ["max_tokens": -1]],
            ["reasoning": ["max_tokens": 1.5]], ["reasoning": ["max_tokens": "1024"]],
            ["reasoning": ["summary": "verbose"]], ["reasoning": ["summary": true]],
            ["reasoning": ["generate_summary": "Auto"]], ["reasoning": ["context": "every_turn"]],
            ["reasoning": ["context": "All_Turns"]], ["reasoning": ["context": true]],
            ["reasoning": ["mode": "pro"]], ["reasoning": ["mode": true]],
            ["reasoning": ["effort": "high"], "reasoning_effort": "low "],
            ["reasoning": ["enabled": false, "unrecognized": true]],
            ["clear_thinking": false, "chat_template_kwargs": ["clear_thinking": "true"]],
            ["chat_template_kwargs": ["thinking": "true"]],
            ["chat_template_kwargs": ["unrecognized": true]],
        ]
        for var body in controls {
            body["model"] = "fixture-glm5-not-registered"
            body["messages"] = [["role": "user", "content": "Hello."]]
            let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self,
                from: JSONSerialization.data(withJSONObject: body))
            #expect(evidence.invalid)
            #expect(throws: (any Error).self) { try evidence.validate() }
            #expect(evidence.refusalReason == .unsupportedReasoningControl, "\(body)")
        }
    }

    @Test func precedenceValidatesEveryAliasAndDateCaptureRetainsEvidence() throws {
        let body = Data(#"{"model":"m","messages":[],"reasoning":{"effort":"high"},"reasoning_effort":"low","clear_thinking":false,"chat_template_kwargs":{"reasoning_effort":"max","clear_thinking":true}}"#.utf8)
        let (request, controls) = try requestAndControls(body)
        let captured = controls.resolvingPromptDate(at: Date(timeIntervalSince1970: 0))
        #expect(captured.rawGLM5Controls == controls.rawGLM5Controls)
        let context = try GLM5NextPromptPolicy.additionalContext(request: request, controls: captured)
        #expect(context["reasoning_effort"] as? String == "high")
        #expect(context["clear_thinking"] as? Bool == false)
    }

    @Test func decodedControlsCarryClearThinkingWithTopLevelPrecedence() throws {
        for (json, expected) in [
            (#"{"clear_thinking":true}"#, true),
            (#"{"chat_template_kwargs":{"clear_thinking":true}}"#, true),
            (#"{"clear_thinking":false,"chat_template_kwargs":{"clear_thinking":true}}"#, false),
            (#"{}"#, nil),
        ] as [(String, Bool?)] {
            let controls = ProviderLoop.extractChatTemplateControls(from: Data(json.utf8))
            #expect(controls.clearThinking == expected, "\(json)")
            #expect(controls.clearThinking == controls.rawGLM5Controls.clearThinking)
        }
    }

    @Test func forcedAndJSONModesRenderTheirInstructionsWithoutConstraints() throws {
        let tool = OpenAITool(function: .init(name: "ping", parameters: .object([
            "type": .string("object"), "properties": .object([:]),
        ])))
        let other = OpenAITool(function: .init(name: "pong", parameters: .object([
            "type": .string("object"), "properties": .object([:]),
        ])))
        // Forced choices render the shared forcing instruction; the call is
        // withheld and validated after generation. Named offers one function.
        for (choice, offered) in [(OpenAIToolChoice.mode(.required), ["ping", "pong"]), (.function(name: "ping"), ["ping"])] {
            let request = OpenAIChatCompletionRequest(model: "m", messages: [.init(role: .user, content: .text("Hi"))],
                tools: [tool, other], toolChoice: choice)
            let input = try GLM5NextPromptPolicy.normalizedTextInput(request: request,
                prepared: ToolChoicePromptPolicy.prepare(request, modelType: "glm5_next"), controls: .init())
            let names = input.tools?.compactMap { tool -> String? in
                guard case .object(let function)? = tool["function"] as? Jinja.Value,
                    case .string(let name)? = function["name"] else { return nil }
                return name
            }
            #expect(names == offered)
            let instruction = input.messages.compactMap { message -> String? in
                if case .string(let text)? = message["content"] as? Jinja.Value { return text }
                return nil
            }
            #expect(instruction.contains { $0.contains("Your entire response must consist of") })
        }
        // JSON output renders unchanged; its answer is withheld and validated
        // after generation, never constrained by the prompt policy.
        let json = OpenAIChatCompletionRequest(model: "m", messages: [], responseFormat: .jsonObject())
        let jsonPrepared = try ToolChoicePromptPolicy.prepare(json, modelType: "glm5_next")
        #expect(jsonPrepared.glmResponseFormat != nil && jsonPrepared.responseFormat == nil)
        _ = try GLM5NextPromptPolicy.normalizedTextInput(request: json, prepared: jsonPrepared, controls: .init())
        #expect(try ToolChoicePromptPolicy.prepare(json, modelType: "qwen3_5").glmResponseFormat == nil)
        let none = OpenAIChatCompletionRequest(model: "m", messages: [], tools: [tool], toolChoice: .mode(.none), parallelToolCalls: false)
        let prepared = try ToolChoicePromptPolicy.prepare(none, modelType: "glm5_next")
        #expect(!prepared.allowsParallelCalls)
        #expect(try GLM5NextPromptPolicy.normalizedTextInput(request: none, prepared: prepared, controls: .init()).tools == nil)
    }

    @Test func toolHistoryCorrelationIsExactAndArgumentsMustBeObjects() throws {
        func request(id: String, resultID: String, arguments: String = "{}") -> OpenAIChatCompletionRequest {
            .init(model: "m", messages: [
                .init(role: .assistant, content: .null,
                    toolCalls: [.init(id: id, function: .init(name: "f", arguments: arguments))]),
                .init(role: .tool, content: .text("result"), toolCallID: resultID),
            ])
        }
        func refuses(_ candidate: OpenAIChatCompletionRequest) {
            #expect(throws: (any Error).self) {
                try GLM5NextPromptPolicy.normalizedTextInput(request: candidate,
                    prepared: ToolChoicePromptPolicy.prepare(candidate, modelType: "glm5_next"), controls: .init())
            }
        }
        for candidate in [request(id: "é", resultID: "e\u{301}"), request(id: "a", resultID: "b"),
            request(id: "a", resultID: "a", arguments: "[null]"), request(id: "a", resultID: "a", arguments: "{bad}")] {
            refuses(candidate)
        }
        // Read as the reference server reads them by default
        // (`historyArgumentsTheReferenceServersAcceptAreServed`).
        GLM5NextPromptPolicy.$referenceToolHistoryForTesting.withValue(false) {
            refuses(request(id: "a", resultID: "a", arguments: "{\"n\":18446744073709551615}"))
            refuses(request(id: "a", resultID: "a", arguments: "{\"n\":1,\"n\":2}"))
        }
    }

    @Test func actualModelIdentityRestoresRawSchemasWithoutChangingOtherFamilies() throws {
        let body = Data(#"{"model":"arbitrary","model_type":"glm5_next","messages":[{"role":"user","content":"Hi"}],"tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object","properties":{"allow":true,"flag":{"type":["boolean","null"]},"count":{"type":["integer","null"]},"text":{"type":["string","null"]}}}}}]}"#.utf8)
        // Keep fixture syntax failures separate from normalization failures.
        _ = try JSONSerialization.jsonObject(with: body)
        // The old model-blind decode remains unchanged for all other families.
        let legacy = try ProviderLoop.decodeOpenAIRequest(body)
        let other = try ProviderLoop.decodeOpenAIRequest(body, modelType: "llama")
        let nativeRequest = try ProviderLoop.decodeOpenAIRequest(body, modelType: "glm5_next")
        #expect(legacy.tools == other.tools)
        #expect(legacy.tools != nativeRequest.tools)
        let controls = ProviderLoop.extractChatTemplateControls(from: body)
        let native = try ProviderPromptContractPipeline.normalizedInput(
            prepared: ToolChoicePromptPolicy.prepare(legacy, modelType: "glm5_next"),
            request: legacy, modelType: "glm5_next", templateControls: controls)
        let tools = try #require(native.tools)
        let rendered = try Template("{{ tools | tojson(ensure_ascii=False) }}").render([
            "tools": try Jinja.Value(any: tools)
        ])
        #expect(rendered.contains(#""allow":true"#))
        #expect(rendered.contains(#""type":["boolean","null"]"#))
        #expect(rendered.contains(#""type":["integer","null"]"#))
        #expect(rendered.contains(#""type":["string","null"]"#))
        #expect(!rendered.contains("x-darkbloom-original-boolean-schema"))
    }

    @Test func forgedInternalMarkersFailOnlyAfterActualGLMIdentityIsSelected() throws {
        let body = Data(#"{"model":"not-a-native-grant","model_type":"glm5_next","messages":[{"role":"user","content":"Hi"}],"tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object","properties":{"x":{"type":"string","x-darkbloom-original-boolean-schema":true}}}}}]}"#.utf8)
        let controls = ProviderLoop.extractChatTemplateControls(from: body)
        #expect(controls.rawGLM5Controls.invalid)
        #expect(controls.rawGLM5Controls.refusalReason == .reservedToolSchemaMetadata)
        #expect(throws: (any Error).self) {
            try ProviderLoop.decodeOpenAIRequest(body, modelType: "glm5_next")
        }
        #expect(throws: (any Error).self) {
            try ProviderPromptContractPipeline.validateNativeControls(controls, modelType: "glm5_next")
        }
        // Caller model_type is not authority; existing non-GLM decoding and
        // validation retain their old treatment of coordinator-owned markers.
        _ = try ProviderLoop.decodeOpenAIRequest(body, modelType: "llama")
        try ProviderPromptContractPipeline.validateNativeControls(controls, modelType: "llama")
        let propertyName = Data(#"{"model":"m","messages":[],"tools":[{"function":{"name":"f","parameters":{"type":"object","properties":{"x-darkbloom-original-boolean-schema":{"type":"string"}}}}}]}"#.utf8)
        #expect(!ProviderLoop.extractChatTemplateControls(from: propertyName).rawGLM5Controls.invalid)
    }

    @Test func responsesUsesTheSameCanonicalControlsAndRejectsMalformedAliases() throws {
        let body = Data(#"{"model":"m","input":"Hi","reasoning":{"effort":"high"},"clear_thinking":true}"#.utf8)
        let local = try JSONDecoder().decode(LocalResponseRequest.self, from: body)
        let chat = local.request.chatCompletionRequest
        let input = try ProviderPromptContractPipeline.normalizedInput(
            prepared: ToolChoicePromptPolicy.prepare(chat, modelType: "glm5_next"),
            request: chat, modelType: "glm5_next", templateControls: local.templateControls)
        #expect(input.additionalContext?["reasoning_effort"] as? String == "high")
        #expect(input.additionalContext?["clear_thinking"] as? Bool == true)
        let malformed = Data(#"{"model":"m","input":"Hi","reasoning":{"effort":"high"},"clear_thinking":"true"}"#.utf8)
        let invalid = try JSONDecoder().decode(LocalResponseRequest.self, from: malformed)
        #expect(throws: (any Error).self) {
            try ProviderPromptContractPipeline.validateNativeControls(invalid.templateControls, modelType: "glm5_next")
        }
        try ProviderPromptContractPipeline.validateNativeControls(invalid.templateControls, modelType: "llama")
        let disabled = try JSONDecoder().decode(LocalResponseRequest.self,
            from: Data(#"{"model":"m","input":"Hi","reasoning":{"effort":"none"}}"#.utf8))
        let disabledChat = disabled.request.chatCompletionRequest
        let thinkingOff = try ProviderPromptContractPipeline.normalizedInput(
            prepared: ToolChoicePromptPolicy.prepare(disabledChat, modelType: "glm5_next"),
            request: disabledChat, modelType: "glm5_next", templateControls: disabled.templateControls)
        #expect(thinkingOff.additionalContext?["enable_thinking"] as? Bool == false)
    }

    private static let returnedThought = "Boston needs the weather tool; call it in fahrenheit."

    /// OpenRouter's returned-reasoning turn: the weather tool its tests
    /// declare (closed schema, `strict` when asked), an assistant call with
    /// the `assistant` fields (its reasoning) merged in, and the tool result.
    /// `controls` is a JSON object merged into the request.
    private func returnedReasoningConversation(
        assistant fields: [String: Any], controls: String = "{}", strict: Bool = false
    ) throws -> Data {
        var assistant: [String: Any] = [
            "role": "assistant", "content": "",
            "tool_calls": [[
                "id": "call_weather", "type": "function",
                "function": ["name": "get_current_weather",
                             "arguments": #"{"location":"Boston, MA","unit":"fahrenheit"}"#],
            ]],
        ]
        assistant.merge(fields) { _, added in added }
        var function: [String: Any] = [
            "name": "get_current_weather", "description": "Get the current weather in a given location",
            "parameters": [
                "type": "object", "additionalProperties": false, "required": ["location", "unit"],
                "properties": [
                    "location": ["type": "string", "description": "The city and state, e.g. San Francisco, CA"],
                    "unit": ["type": "string", "enum": ["celsius", "fahrenheit"]],
                ],
            ] as [String: Any],
        ]
        if strict { function["strict"] = true }
        var body: [String: Any] = [
            "model": "glm-5.3-flash", "stream": true,
            "messages": [
                ["role": "user", "content": "What is the weather like in Boston, MA in fahrenheit?"],
                assistant,
                ["role": "tool", "tool_call_id": "call_weather", "content": #"{"temperature":72}"#],
            ],
            "tools": [["type": "function", "function": function]],
        ]
        let merged = try #require(JSONSerialization.jsonObject(with: Data(controls.utf8)) as? [String: Any])
        body.merge(merged) { _, added in added }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// OpenRouter returns an earlier turn's reasoning as `reasoning` or
    /// `reasoning_details` (`reasoning_content` is its alias). Each renders
    /// exactly as `reasoning_content`, which the template keeps in history
    /// while `clear_thinking` is false. Summary and encrypted details carry no
    /// replayable text and are skipped.
    @Test func returnedAssistantReasoningRendersLikeReasoningContent() throws {
        let template = try shippedTemplate()
        let thought = Self.returnedThought
        let half = thought.index(thought.startIndex, offsetBy: 20)
        func text(_ value: String) -> [String: Any] {
            ["type": "reasoning.text", "text": value, "signature": NSNull(), "id": NSNull(), "format": "unknown"]
        }
        let opaque: [[String: Any]] = [
            ["type": "reasoning.summary", "summary": "Weather lookup.", "format": "anthropic-claude-v1", "index": 0],
            ["type": "reasoning.encrypted", "data": "ZW5jcnlwdGVk", "format": "anthropic-claude-v1", "index": 1],
        ]
        func rendered(_ reasoning: [String: Any]) throws -> [String] {
            try remoteAndLocalInputs(returnedReasoningConversation(assistant: reasoning)).map {
                try render($0, with: template)
            }
        }
        let expected = try rendered(["reasoning_content": thought])
        #expect(expected[0] == expected[1])
        #expect(expected[0].contains("<|assistant|><think>\(thought)</think><tool_call>get_current_weather"))
        for spelling: [String: Any] in [
            ["reasoning": thought],
            ["reasoning_details": [text(thought)]],
            ["reasoning_details": opaque + [text(String(thought[..<half])), text(String(thought[half...]))]],
            ["reasoning": thought, "reasoning_details": [text(thought)]],
            ["reasoning": "", "reasoning_details": [text(thought)]],
            ["content": NSNull(), "reasoning_details": [text(thought)]],
            ["reasoning_content": thought, "reasoning": "stale", "reasoning_details": [text("stale")]],
            // `thinking` is read as `reasoning_content` on every family, and
            // beats `reasoning`, as in transformers; one that aliases nothing
            // (not a string, or empty) leaves GLM's own reading in place.
            ["thinking": thought],
            ["thinking": thought, "reasoning": "stale", "reasoning_details": [text("stale")]],
            ["thinking": 7, "reasoning": thought],
            ["thinking": "", "reasoning_details": [text(thought)]],
        ] {
            #expect(try rendered(spelling) == expected, "\(spelling.keys.sorted())")
        }
        // Without replayable text the turn keeps the template's empty block.
        let empty = try rendered([:])
        #expect(empty[0].contains("<|assistant|><think></think><tool_call>"))
        for spelling: [String: Any] in [
            ["reasoning_details": opaque], ["reasoning": NSNull(), "reasoning_details": NSNull()],
            ["reasoning": ["text": thought]], ["reasoning_details": "not a list"],
        ] {
            #expect(try rendered(spelling) == empty, "\(spelling.keys.sorted())")
        }
        // `clear_thinking` still drops it before the last user turn.
        var cleared = try #require(JSONSerialization.jsonObject(
            with: returnedReasoningConversation(assistant: ["reasoning": thought])) as? [String: Any])
        cleared["clear_thinking"] = true
        cleared["messages"] = (cleared["messages"] as? [Any] ?? []) + [["role": "user", "content": "Thanks"]]
        let clearedRender = try render(normalized(JSONSerialization.data(withJSONObject: cleared)), with: template)
        #expect(!clearedRender.contains(thought) && clearedRender.contains("<|assistant|><think></think><tool_call>"))
    }

    /// A marker-only system turn is dropped from the request, and from the
    /// captured returned reasoning aligned with it, on a directly decoded
    /// request both with automatic and required tool choice. Without aligned
    /// capture, the dropped system turn shifted every later index and the
    /// assistant reasoning was omitted.
    @Test(arguments: [false, true])
    func markerOnlySystemKeepsReturnedReasoningOnDirectDecode(required: Bool) throws {
        let template = try shippedTemplate()
        let thought = Self.returnedThought
        let controls = required ? #"{"tool_choice":"required"}"# : "{}"
        let textDetail: [String: Any] = ["type": "reasoning.text", "text": thought]
        for spelling: [String: Any] in [
            ["reasoning": thought],
            ["reasoning_details": [textDetail]],
        ] {
            let clean = try normalized(returnedReasoningConversation(
                assistant: ["reasoning_content": thought], controls: controls))
            let expected = try render(clean, with: template)
            var marked = try #require(JSONSerialization.jsonObject(with: returnedReasoningConversation(
                assistant: spelling, controls: controls)) as? [String: Any])
            let messages = try #require(marked["messages"] as? [Any])
            marked["messages"] = [["role": "system", "content": "\n\n<total_tokens>9 tokens left</total_tokens>"]] + messages
            let input = try directlyDecodedInput(JSONSerialization.data(withJSONObject: marked))
            func field(_ message: [String: any Sendable], _ key: String) -> String? {
                if case .string(let text)? = message[key] as? Jinja.Value { return text }
                return message[key] as? String
            }
            let assistant = try #require(input.messages.first { field($0, "role") == "assistant" })
            #expect(field(assistant, "reasoning_content") == thought)
            let rendered = try render(input, with: template)
            #expect(rendered == expected)
            #expect(rendered.contains("<|assistant|><think>\(thought)</think><tool_call>"))
            #expect(!rendered.contains("<total_tokens>"))
        }
    }

    /// OpenRouter's `reasoning-content-return` request shapes: the returned
    /// tool turn with OpenRouter's reasoning fields, GLM's own API spelling of
    /// the thinking switch, or OpenRouter's `strict` weather tool. MiMo and
    /// Nemotron Super serve each. GLM served only the first and refused the
    /// others with `invalid_request` before rendering, and refused OpenRouter's
    /// `reasoning.context` and `reasoning.mode` until they were recognized.
    @Test(arguments: [
        ("{}", false),
        (#"{"reasoning":null}"#, false),
        (#"{"reasoning":{"enabled":true,"effort":null,"max_tokens":null,"exclude":false}}"#, false),
        (#"{"reasoning":{"effort":"high","summary":"auto"}}"#, false),
        (#"{"reasoning":{"effort":"max","generate_summary":"detailed"}}"#, false),
        (#"{"include_reasoning":null}"#, false),
        (#"{"include_reasoning":true,"reasoning":{"enabled":true,"exclude":null}}"#, false),
        (#"{"thinking":{"type":"enabled","clear_thinking":false}}"#, false),
        (#"{"thinking":{"type":"enabled"}}"#, false),
        (#"{"thinking":true}"#, false),
        (#"{"thinking":null}"#, false),
        (#"{"reasoning":{"effort":"high","context":"auto","mode":"standard"}}"#, false),
        ("{}", true),
        (#"{"reasoning":{"enabled":true}}"#, true),
        (#"{"reasoning":{"enabled":true,"context":"all_turns"}}"#, true),
    ])
    func openRouterReasoningContentReturnRequestIsServed(controls: String, strict: Bool) throws {
        let template = try shippedTemplate()
        let body = try returnedReasoningConversation(
            assistant: ["reasoning_content": Self.returnedThought], controls: controls, strict: strict)
        let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: body)
        #expect(!evidence.invalid && !evidence.disablesThinking && !evidence.excludesReasoning)
        for input in try remoteAndLocalInputs(body) {
            #expect(input.additionalContext?["enable_thinking"] == nil)
            #expect(input.additionalContext?["clear_thinking"] as? Bool == false)
            let rendered = try render(input, with: template)
            #expect(rendered.contains("<|assistant|><think>\(Self.returnedThought)</think><tool_call>"))
            #expect(rendered.hasSuffix(#"<tool_response>{"temperature":72}</tool_response><|assistant|><think>"#))
        }
    }

    /// `reasoning.context: current_turn` keeps the reasoning returned on the
    /// current turn's call and drops it once a later user turn follows,
    /// exactly as `clear_thinking: true` does; `all_turns` keeps it.
    @Test func currentTurnReasoningContextRendersLikeClearThinking() throws {
        let template = try shippedTemplate()
        let thought = Self.returnedThought
        func rendered(_ controls: String, laterUserTurn: Bool) throws -> [String] {
            var body = try #require(JSONSerialization.jsonObject(with: returnedReasoningConversation(
                assistant: ["reasoning": thought], controls: controls)) as? [String: Any])
            if laterUserTurn {
                body["messages"] = (body["messages"] as? [Any] ?? []) + [["role": "user", "content": "Thanks"]]
            }
            return try remoteAndLocalInputs(JSONSerialization.data(withJSONObject: body)).map {
                try render($0, with: template)
            }
        }
        for laterUserTurn in [false, true] {
            let current = try rendered(#"{"reasoning":{"context":"current_turn"}}"#, laterUserTurn: laterUserTurn)
            #expect(try current == rendered(#"{"clear_thinking":true}"#, laterUserTurn: laterUserTurn))
            #expect(current[0].contains("<think>\(thought)</think>") == !laterUserTurn)
            let all = try rendered(#"{"reasoning":{"context":"all_turns"}}"#, laterUserTurn: laterUserTurn)
            #expect(all[0].contains("<think>\(thought)</think>"))
        }
    }

    /// A returned call without arguments (`""`) renders like `{}`, as MiMo,
    /// Nemotron Super and vLLM read it.
    @Test func emptyHistoryArgumentsRenderAsAnEmptyObject() throws {
        let template = try shippedTemplate()
        func rendered(_ arguments: String) throws -> [String] {
            try remoteAndLocalInputs(returnedReasoningConversation(assistant: [
                "reasoning_content": Self.returnedThought,
                "tool_calls": [["id": "call_weather", "type": "function",
                                "function": ["name": "get_current_weather", "arguments": arguments]]],
            ])).map { try render($0, with: template) }
        }
        let empty = try rendered("")
        #expect(try empty == rendered("{}"))
        #expect(empty[0].contains("</think><tool_call>get_current_weather</tool_call><|observation|>"))
    }

    /// A legacy `function_call` and its `role: function` result, which OpenAI
    /// still accepts, render like the `tool_calls` spelling they decode to;
    /// the result was refused as unmatched because it carried no call ID.
    @Test func legacyFunctionCallHistoryRendersLikeItsToolCallSpelling() throws {
        let template = try shippedTemplate()
        func rendered(_ turns: String) throws -> String {
            let body = Data(#"{"model":"m","messages":[{"role":"user","content":"weather?"},\#(turns)],"tools":[{"type":"function","function":{"name":"get_weather","parameters":{"type":"object","properties":{"city":{"type":"string"}}}}}]}"#.utf8)
            return try render(try normalized(body), with: template)
        }
        let expected = try rendered(#"{"role":"assistant","content":null,"tool_calls":[{"id":"call_legacy_1","type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"SF\"}"}}]},{"role":"tool","tool_call_id":"call_legacy_1","content":"sunny"}"#)
        #expect(expected.hasSuffix("<|observation|><tool_response>sunny</tool_response><|assistant|><think>"))
        #expect(try rendered(#"{"role":"assistant","content":null,"function_call":{"name":"get_weather","arguments":"{\"city\":\"SF\"}"}},{"role":"function","name":"get_weather","content":"sunny"}"#) == expected)
    }

    /// A tool result pairs with its call by ID and the template never renders
    /// its `name`, so a name that differs from the call (empty, or the
    /// unprefixed name an MCP client reports) renders like no name.
    @Test func toolResultNameIsNotComparedWithItsCall() throws {
        let template = try shippedTemplate()
        func rendered(_ name: String?) throws -> [String] {
            let field = name.map { #","name":"\#($0)""# } ?? ""
            let body = Data(#"{"model":"m","messages":[{"role":"user","content":"go"},{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"mcp__fs__read","arguments":"{\"path\":\"a\"}"}}]},{"role":"tool","tool_call_id":"c1"\#(field),"content":"R"}],"tools":[{"type":"function","function":{"name":"mcp__fs__read","parameters":{"type":"object","properties":{"path":{"type":"string"}}}}}]}"#.utf8)
            return try remoteAndLocalInputs(body).map { try render($0, with: template) }
        }
        let unnamed = try rendered(nil)
        #expect(unnamed[0].hasSuffix("<|observation|><tool_response>R</tool_response><|assistant|><think>"))
        for name in ["mcp__fs__read", "read", ""] {
            #expect(try rendered(name) == unnamed, "\(name)")
        }
    }

    /// GLM's API spells history clearing inside `thinking`; the top-level and
    /// template-kwargs spellings keep precedence.
    @Test func thinkingObjectClearThinkingYieldsToTheOtherSpellings() throws {
        func clear(_ controls: String) throws -> Bool? {
            let body = try returnedReasoningConversation(assistant: [:], controls: controls)
            let values = try remoteAndLocalInputs(body).map { $0.additionalContext?["clear_thinking"] as? Bool }
            #expect(Set(values).count == 1, "\(controls)")
            return values[0]
        }
        #expect(try clear(#"{"thinking":{"type":"enabled","clear_thinking":true}}"#) == true)
        #expect(try clear(#"{"thinking":{"clear_thinking":true},"clear_thinking":false}"#) == false)
        #expect(try clear(#"{"thinking":{"clear_thinking":true},"chat_template_kwargs":{"clear_thinking":false}}"#)
            == false)
    }

    /// OpenRouter's captured tool-test requests, byte for byte as the platform
    /// conformance fixtures hold them (`orIncidentOmitted` and `orIncidentAuto`
    /// in `coordinator/tests/internal/conformance/incident_fixtures.go`).
    private static let capturedOpenRouterToolOmitted = #"{"messages":[{"content":"What is the weather like in Boston, MA in fahrenheit?","role":"user"}],"reasoning":{"enabled":false},"stream":true,"tools":[{"function":{"description":"Get the current weather in a given location","name":"get_current_weather","parameters":{"additionalProperties":false,"properties":{"location":{"description":"The city and state, e.g. San Francisco, CA","type":"string"},"unit":{"enum":["celsius","fahrenheit"],"type":"string"}},"required":["location","unit"],"type":"object"},"strict":true},"type":"function"}]}"#
    private static let capturedOpenRouterToolAuto = #"{"messages":[{"content":"What is the weather like in Boston, MA in fahrenheit?","role":"user"}],"reasoning":{"enabled":false},"stream":true,"tool_choice":"auto","tools":[{"function":{"description":"Get the current weather in a given location","name":"get_current_weather","parameters":{"additionalProperties":false,"properties":{"location":{"description":"The city and state, e.g. San Francisco, CA","type":"string"},"unit":{"enum":["celsius","fahrenheit"],"type":"string"}},"required":["location","unit"],"type":"object"},"strict":true},"type":"function"}]}"#

    /// A captured body plus the routed `model` it lacks, as the platform
    /// fixture adds it; `fields` replace top-level members.
    private func capturedOpenRouterRequest(_ captured: String, replacing fields: [String: Any] = [:]) throws -> Data {
        var body = try #require(JSONSerialization.jsonObject(with: Data(captured.utf8)) as? [String: Any])
        body["model"] = "glm-5.3-flash"
        body.merge(fields) { _, replacement in replacement }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Both paths, including the serving tool-stream handler, to the shipped
    /// template. The captured requests turn thinking off.
    private func renderedThinkingOffToolRequest(_ body: Data) throws -> [String] {
        let (request, _) = try requestAndControls(body)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "glm5_next")
        _ = try ToolStreamPreparation.makeHandler(request: request, prepared: prepared, modelType: "glm5_next")
        let evidence = try JSONDecoder().decode(GLM5NextPromptPolicy.RawControls.self, from: body)
        #expect(!evidence.invalid && evidence.disablesThinking && !evidence.requestsThinking)
        let template = try shippedTemplate()
        return try remoteAndLocalInputs(body).map { input in
            #expect(input.additionalContext?["enable_thinking"] as? Bool == false)
            return try render(input, with: template)
        }
    }

    /// OpenRouter's `tool-choice-auto`, `tool-call-step-1` and `tool-choice-none`
    /// shapes: its captured `strict` weather tool with `tool_choice` omitted,
    /// `auto` and `none`. GLM refused each with `invalid_request`.
    @Test(arguments: ["omitted", "auto", "none"])
    func capturedOpenRouterToolRequestIsServed(toolChoice: String) throws {
        #expect(sha(Data(Self.capturedOpenRouterToolOmitted.utf8))
            == "f0f8f60c48d944fb9270c6facfd5cc0c5543fc37b48cce6ef847abe3be8f2150")
        #expect(sha(Data(Self.capturedOpenRouterToolAuto.utf8))
            == "d63598aad05a4e1dda12a82c119616c490de714f1a51328b39eb598b6229844b")
        let body = try toolChoice == "omitted"
            ? capturedOpenRouterRequest(Self.capturedOpenRouterToolOmitted)
            : capturedOpenRouterRequest(Self.capturedOpenRouterToolAuto,
                replacing: toolChoice == "none" ? ["tool_choice": "none"] : [:])
        for rendered in try renderedThinkingOffToolRequest(body) {
            #expect(rendered.hasSuffix("<|user|>What is the weather like in Boston, MA in fahrenheit?<|assistant|><think>"))
            #expect(!rendered.contains("strict"))
            if toolChoice == "none" {
                #expect(!rendered.contains("get_current_weather"))
                #expect(rendered.contains("Do not call any tool."))
            } else {
                // The declaration renders unchanged, closed schema included.
                #expect(rendered.contains(#"""
                    <tools>
                    {"description": "Get the current weather in a given location", "name": "get_current_weather", "parameters": {"additionalProperties":false,"properties":{"location":{"description":"The city and state, e.g. San Francisco, CA","type":"string"},"unit":{"enum":["celsius","fahrenheit"],"type":"string"}},"required":["location","unit"],"type":"object"}}
                    </tools>
                    """#))
            }
        }
    }

    /// OpenRouter's `tool-call-step-5` shape: the captured `strict` tool after
    /// five completed calls, two of which return their reasoning.
    @Test func capturedOpenRouterToolServesAFiveStepConversation() throws {
        var body = try #require(JSONSerialization.jsonObject(
            with: capturedOpenRouterRequest(Self.capturedOpenRouterToolAuto)) as? [String: Any])
        var messages = try #require(body["messages"] as? [[String: Any]])
        let cities = ["Boston, MA", "Cambridge, MA", "Providence, RI", "Hartford, CT", "Portland, ME"]
        for (step, city) in cities.enumerated() {
            let id = "call_step_\(step + 1)"
            var call: [String: Any] = [
                "role": "assistant", "content": NSNull(),
                "tool_calls": [["id": id, "type": "function", "function": [
                    "name": "get_current_weather",
                    "arguments": #"{"location":"\#(city)","unit":"fahrenheit"}"#,
                ]]],
            ]
            if !step.isMultiple(of: 2) { call["reasoning"] = "Next: \(cities[step])." }
            messages.append(call)
            messages.append(["role": "tool", "tool_call_id": id,
                             "content": #"{"temperature":\#(60 + step),"unit":"fahrenheit"}"#])
        }
        body["messages"] = messages
        for rendered in try renderedThinkingOffToolRequest(JSONSerialization.data(withJSONObject: body)) {
            #expect(rendered.components(separatedBy: "<tool_call>get_current_weather").count == 6)
            #expect(rendered.components(separatedBy: "<|observation|><tool_response>").count == 6)
            #expect(rendered.contains("<|assistant|><think>Next: Cambridge, MA.</think><tool_call>"))
            #expect(rendered.contains("<|assistant|><think>Next: Hartford, CT.</think><tool_call>"))
            #expect(rendered.hasSuffix(#"<tool_response>{"temperature":64,"unit":"fahrenheit"}</tool_response><|assistant|><think>"#))
        }
    }

    /// An exact number is kept. One no JSON value holds exactly, which vLLM and
    /// the OpenAI API accept, is read by default as the typed schema holds it
    /// (its nearest double); with the switch off it is refused before the typed
    /// schema can round it.
    @Test func exactLargeSchemaNumbersArePreservedAndInexactOnesRounded() throws {
        func tools(_ number: String) -> Data {
            Data(#"{"model":"m","messages":[],"tools":[{"function":{"name":"f","parameters":{"type":"object","properties":{"n":{"type":"integer","enum":[\#(number)]}}}}}]}"#.utf8)
        }
        func renderedTools(_ number: String) throws -> String {
            try Template("{{ tools | tojson(ensure_ascii=False) }}").render([
                "tools": try Jinja.Value(any: normalized(tools(number)).tools)
            ])
        }
        #expect(try renderedTools("9223372036854775807").contains("9223372036854775807"))
        let inexact = tools("18446744073709551615")
        #expect(ProviderLoop.extractChatTemplateControls(from: inexact).rawGLM5Controls.refusalReason == nil)
        #expect(try renderedTools("18446744073709551615") == renderedTools("1.8446744073709552e+19"))
        try GLM5NextPromptPolicy.$referenceToolHistoryForTesting.withValue(false) { () throws in
            #expect(throws: (any Error).self) { try normalized(inexact) }
            let inexactControls = ProviderLoop.extractChatTemplateControls(from: inexact)
            #expect(inexactControls.rawGLM5Controls.refusalReason == .invalidToolSchema)
            #expect(try renderedTools("9223372036854775807").contains("9223372036854775807"))
        }
    }

    /// Every request shape GLM refuses while its prompt is prepared names the
    /// closed reason `darkbloom logs` shows for it.
    @Test func promptRefusalsNameTheirReason() throws {
        let user = #"{"role":"user","content":"q"}"#
        let call = #"{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"f","arguments":"{}"}}]}"#
        let result = #"{"role":"tool","tool_call_id":"c1","content":"r"}"#
        func arguments(_ raw: String) -> String {
            #"{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"f","arguments":\#(raw)}}]}"#
        }
        let declared = #""tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object"}}}]"#
        let cases: [(messages: [String], fields: String, reason: InferenceRefusalReason)] = [
            ([user, call], "", .unansweredToolCall),
            ([user, call, user], "", .unansweredToolCall),
            ([user, call, #"{"role":"tool","tool_call_id":"c2","content":"r"}"#], "", .unmatchedToolResult),
            ([user, call, result, result], "", .unmatchedToolResult),
            ([user, #"{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"f","arguments":"{}"}},{"id":"c1","type":"function","function":{"name":"f","arguments":"{}"}}]}"#, result],
             "", .invalidToolHistory),
            ([user, arguments(#""{bad}""#), result], "", .invalidToolArguments),
            ([user, arguments(#""{\"a\":1}</arg_value><arg_key>x</arg_key><arg_value>garbage""#), result], "",
             .invalidToolArguments),
            ([#"{"role":"user","content":[{"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgo="}}]}"#],
             "", .nonTextContent),
            ([user], #""response_format":{"type":"json_schema"}"#, .unsupportedResponseFormat),
            ([user], #""tools":[{"type":"function","function":{"name":"a.b","parameters":{"type":"object"}}}]"#,
             .invalidToolDeclaration),
            ([user], #""tools":[{"type":"function","function":{"name":"f"}},{"type":"function","function":{"name":"f"}}]"#,
             .invalidToolDeclaration),
            ([user], declared + #","tool_choice":{"type":"function","function":{"name":"g"}}"#, .invalidToolChoice),
            ([user], #""tool_choice":"required","tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object","properties":{"x":{"anyOf":[{"type":"string"},{"type":"null"}]}}}}}]"#,
             .unsupportedForcedToolChoice),
        ]
        func expectRefusals(_ cases: [(messages: [String], fields: String, reason: InferenceRefusalReason)]) {
            for (messages, fields, reason) in cases {
                let extra = fields.isEmpty ? "" : "," + fields
                let body = Data(#"{"model":"m","messages":[\#(messages.joined(separator: ","))]\#(extra)}"#.utf8)
                do {
                    _ = try normalized(body)
                    Issue.record("served: \(reason)")
                } catch {
                    #expect(InferenceRefusalReason(promptRefusal: error) == reason, "\(reason): \(error)")
                }
            }
        }
        expectRefusals(cases)
        // Served by default (`historyArgumentsTheReferenceServersAcceptAreServed`).
        GLM5NextPromptPolicy.$referenceToolHistoryForTesting.withValue(false) {
            expectRefusals([
                ([user, arguments(#""{\"n\":1,\"n\":2}""#), result], "", .invalidToolArguments),
                ([user, arguments(#""{\"a\":\"</arg_value>\"}""#), result], "", .nativeDelimiterInHistory),
                ([user, arguments(#""{\"<a>\":1}""#), result], "", .nativeDelimiterInHistory),
            ])
        }
    }

    /// The reason `darkbloom logs` gives each native-control refusal: tool
    /// declarations the GLM capture refuses, and every family's controls.
    @Test func refusedDeclarationsAndControlsNameTheirReason() throws {
        let declarations: [(String, InferenceRefusalReason)] = [
            (#"[{"type":"web_search"}]"#, .unsupportedToolType),
            (#"[{"type":"custom","custom":{"name":"f"}}]"#, .unsupportedToolType),
            (#"[{"type":"function","function":{"description":"no name"}}]"#, .invalidToolDeclaration),
        ]
        for (tools, reason) in declarations {
            let controls = ProviderLoop.extractChatTemplateControls(
                from: Data(#"{"model":"m","messages":[],"tools":\#(tools)}"#.utf8))
            #expect(controls.rawGLM5Controls.refusalReason == reason, "\(tools)")
            #expect(throws: (any Error).self) {
                try ProviderPromptContractPipeline.validateNativeControls(controls, modelType: "glm5_next")
            }
            #expect(ProviderPromptContractPipeline.nativeControlsRefusal(controls, modelType: "glm5_next") == reason)
            // Other families keep their own handling of the same declarations.
            #expect(ProviderPromptContractPipeline.nativeControlsRefusal(controls, modelType: "llama") == nil)
        }
        // MiMo and Flint refuse only reasoning controls.
        let kwargs = ProviderLoop.extractChatTemplateControls(
            from: try body(["chat_template_kwargs": ["unrecognized": true]]))
        for modelType in ["mimo_v2", "flint", "glm5_next"] {
            #expect(throws: (any Error).self) {
                try ProviderPromptContractPipeline.validateNativeControls(kwargs, modelType: modelType)
            }
            #expect(ProviderPromptContractPipeline.nativeControlsRefusal(kwargs, modelType: modelType)
                == .unsupportedReasoningControl, "\(modelType)")
        }
        #expect(ProviderPromptContractPipeline.nativeControlsRefusal(kwargs, modelType: "llama") == nil)
        let served = ProviderLoop.extractChatTemplateControls(from: try body(["reasoning": ["exclude": true]]))
        #expect(ProviderPromptContractPipeline.nativeControlsRefusal(served, modelType: "glm5_next") == nil)
    }

    // MARK: History arguments and tool schemas the reference servers accept

    /// One answered call of `f` whose `arguments` string is `arguments`, with `tools` declared.
    private func historyBody(
        arguments: String,
        tools: String = #"[{"type":"function","function":{"name":"f","parameters":{"type":"object"}}}]"#
    ) throws -> Data {
        let encoded = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
        return Data(#"{"model":"m","messages":[{"role":"user","content":"q"},{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"f","arguments":\#(encoded)}}]},{"role":"tool","tool_call_id":"c1","content":"r"}],"tools":\#(tools)}"#.utf8)
    }

    /// A tool whose parameter `n` declares `number` as its maximum.
    private static func schemaTools(_ number: String) -> String {
        #"[{"type":"function","function":{"name":"f","parameters":{"type":"object","properties":{"n":{"type":"number","maximum":\#(number)}}}}}]"#
    }

    private func renderedBothPaths(_ body: Data, with template: Template) throws -> [String] {
        try remoteAndLocalInputs(body).map { try render($0, with: template) }
    }

    /// Arguments that vLLM's GLM-5.3 serving and the OpenAI API accept but the
    /// exact reading refuses: each renders as the exactly held arguments it is
    /// read as (a repeated key's last value, a number's nearest double), and
    /// GLM tool-call markers in keys and strings render as the text they are.
    @Test func historyArgumentsTheReferenceServersAcceptAreServed() throws {
        let template = try shippedTemplate()
        let equivalents: [(read: String, held: String)] = [
            (#"{"a":1,"a":2}"#, #"{"a":2}"#),
            (#"{"o":{"b":1,"b":"x"},"c":[{"d":1,"d":2}]}"#, #"{"o":{"b":"x"},"c":[{"d":2}]}"#),
            (#"{"n":12345678901234567890}"#, #"{"n":1.2345678901234567e+19}"#),
            (#"{"n":-9223372036854775809}"#, #"{"n":-9.223372036854776e+18}"#),
            (#"{"x":0.10000000000000001}"#, #"{"x":0.1}"#),
            (#"{"x":3.1415926535897931}"#, #"{"x":3.141592653589793}"#),
            (#"{"x":1.7976931348623157e308,"x":2}"#, #"{"x":2}"#),
        ]
        for (read, held) in equivalents {
            #expect(try renderedBothPaths(historyBody(arguments: read), with: template)
                == renderedBothPaths(historyBody(arguments: held), with: template), "\(read)")
        }
        let markers = "x = '<tool_call>g<arg_key>p</arg_key><arg_value>q</arg_value></tool_call>'"
        let texts: [(arguments: String, rendered: String)] = [
            (#"{"s":"\#(markers)"}"#, "<tool_call>f<arg_key>s</arg_key><arg_value>\(markers)</arg_value></tool_call>"),
            (#"{"<path>":"a"}"#, "<tool_call>f<arg_key><path></arg_key><arg_value>a</arg_value></tool_call>"),
            (#"{"":1}"#, "<tool_call>f<arg_key></arg_key><arg_value>1</arg_value></tool_call>"),
        ]
        for (arguments, rendered) in texts {
            for prompt in try renderedBothPaths(historyBody(arguments: arguments), with: template) {
                #expect(prompt.contains(rendered), "\(arguments)")
            }
        }
        // The switch off restores refusing each of them.
        GLM5NextPromptPolicy.$referenceToolHistoryForTesting.withValue(false) {
            for arguments in equivalents.map(\.read) + texts.map(\.arguments) {
                #expect(throws: (any Error).self, "\(arguments)") { try normalized(historyBody(arguments: arguments)) }
            }
        }
    }

    /// What vLLM's GLM-5.3 serving refuses stays refused: arguments that are
    /// not one RFC 8259 JSON object. So do a few shapes Python reads but no
    /// JSON value or rendered object holds (`NaN` and `Infinity`, a number
    /// beyond a double, a lone surrogate, two keys that differ only in Unicode
    /// normalization), and nesting past the provider's 64-level bound.
    @Test func historyArgumentsStillRefuseWhatTheReferenceServerRefuses() throws {
        let refused = [
            "{bad}", #"{"p":"a",}"#, #"{"p":[1,]}"#, #"{"p":"a"}{"p":"a"}"#, "{\"s\":\"a\tb\"}", "{\"s\":\"a\nb\"}",
            "null", "[]", "1", #""s""#, #"{"x":NaN}"#, #"{"x":Infinity}"#, #"{"x":1e400}"#, #"{"x":01}"#,
            #"{"x":.5}"#, #"{"x":1.}"#, #"{"x":1e}"#, #"{"x":-}"#, #"{"x":+1}"#, #"{"s":"\ud800"}"#, #"{"p":"a""#,
            #"{"p" "a"}"#, #"{p:1}"#, #"{'p':1}"#, #"{"\u00e9":1,"e\u0301":2}"#, #"{"o":{"\u00e9":1,"e\u0301":2}}"#,
        ]
        for arguments in refused {
            #expect(GLM5NextHistoryArguments.object(arguments) == nil, "\(arguments)")
            do {
                _ = try normalized(historyBody(arguments: arguments))
                Issue.record("served: \(arguments)")
            } catch {
                #expect(InferenceRefusalReason(promptRefusal: error) == .invalidToolArguments, "\(arguments): \(error)")
            }
        }
        // The request decoder bounds argument nesting before the prompt policy runs.
        let deep = String(repeating: #"{"a":"#, count: 66) + "1" + String(repeating: "}", count: 66)
        #expect(GLM5NextHistoryArguments.object(deep) == nil)
        #expect(throws: (any Error).self) { try normalized(historyBody(arguments: deep)) }
    }

    /// Wherever the native codec reads arguments, the reference reading gives
    /// the same values, so the switch changes nothing the codec accepts.
    @Test func historyArgumentsReaderAgreesWithTheNativeCodec() {
        let accepted = [
            "{}", #" { "path" : "a" } "#, "{\"p\":\"a\"}\n", #"{"x":0.7}"#, #"{"x":1.0}"#, #"{"x":1e-7}"#,
            #"{"x":1E5}"#, #"{"x":-0}"#, #"{"x":9223372036854775807}"#, #"{"x":-9223372036854775808}"#,
            #"{"x":9007199254740993}"#, #"{"x":2.5e-10}"#, #"{"x":12345678901234567000}"#,
            #"{"s":"caf\u00e9 \ud83d\ude00 \"q\" \\ \/ \b\f\n\r\t"}"#,
            #"{"o":{"a":[1,2,{"b":null,"c":true,"d":false}]},"e":[],"f":{}}"#,
            #"{"edits":[{"line":10,"score":0.85}]}"#, #"{"html":"<div class=\"x\">a</div>"}"#, #"{"s":"</think>"}"#,
        ]
        for raw in accepted {
            let native = GLM5NextPromptPolicy.nativeHistoryArguments(raw)
            #expect(native != nil, "\(raw)")
            #expect(GLM5NextHistoryArguments.object(raw) == native, "\(raw)")
        }
    }

    /// Tool schema numbers no JSON value holds exactly are read as the typed
    /// schema reads them; the switch off refuses them.
    @Test func inexactSchemaNumbersAreReadAsTheTypedSchemaReadsThem() throws {
        let template = try shippedTemplate()
        for (read, held) in [("18446744073709551615", "1.8446744073709552e+19"),
                             ("0.12345678901234567890123", "0.12345678901234568"),
                             ("1.7976931348623157e308", "1.7976931348623157e+308")] {
            let body = try historyBody(arguments: "{}", tools: Self.schemaTools(read))
            #expect(ProviderLoop.extractChatTemplateControls(from: body).rawGLM5Controls.refusalReason == nil, "\(read)")
            #expect(try renderedBothPaths(body, with: template)
                == renderedBothPaths(historyBody(arguments: "{}", tools: Self.schemaTools(held)), with: template), "\(read)")
        }
        try GLM5NextPromptPolicy.$referenceToolHistoryForTesting.withValue(false) {
            for read in ["18446744073709551615", "0.12345678901234567890123", "1.7976931348623157e308"] {
                let body = try historyBody(arguments: "{}", tools: Self.schemaTools(read))
                #expect(ProviderLoop.extractChatTemplateControls(from: body).rawGLM5Controls.refusalReason
                    == .invalidToolSchema, "\(read)")
            }
        }
    }

    /// Every request the exact reading accepts renders byte-identically with
    /// the reference reading, which reads only what the exact reading refuses.
    @Test func referenceReadingLeavesEveryAcceptedRequestIdentical() throws {
        let template = try shippedTemplate()
        var bodies = try goldens().cases.map { try JSONEncoder().encode($0.request) }
        for arguments in ["", "{}", #"{"path":"a","offset":0,"limit":200}"#, #"{"x":0.1,"y":1e-7,"z":-0}"#,
                          #"{"x":9223372036854775807,"y":12345678901234567000}"#, #"{"s":"</think> <|user|> [gMASK]"}"#,
                          #"{"todos":[{"content":"a","status":"pending"}],"patch":"{\"a\":[1,{\"b\":\"c\"}]}"}"#] {
            bodies.append(try historyBody(arguments: arguments))
        }
        for number in ["9223372036854775807", "4294967295", "0.1", "1e-9", "-0", "1.5", "9007199254740991"] {
            bodies.append(try historyBody(arguments: #"{"n":1}"#, tools: Self.schemaTools(number)))
        }
        for body in bodies {
            let reference = try renderedBothPaths(body, with: template).map { Data($0.utf8) }
            let exact = try GLM5NextPromptPolicy.$referenceToolHistoryForTesting.withValue(false) {
                try renderedBothPaths(body, with: template).map { Data($0.utf8) }
            }
            #expect(reference == exact)
        }
    }

    /// The switch reaches the installed service and is on unless set off.
    @Test func referenceToolHistorySwitchIsForwardedAndOnByDefault() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(GLM5NextPromptPolicy.referenceToolHistoryEnvironmentKey))
        #expect(GLM5NextPromptPolicy.referenceToolHistoryEnabled
            == !ToolOutputLeniencySwitch.isOff(
                ProcessInfo.processInfo.environment[GLM5NextPromptPolicy.referenceToolHistoryEnvironmentKey]))
        #expect(GLM5NextPromptPolicy.$referenceToolHistoryForTesting.withValue(true) { GLM5NextPromptPolicy.referenceToolHistory })
        #expect(!GLM5NextPromptPolicy.$referenceToolHistoryForTesting.withValue(false) { GLM5NextPromptPolicy.referenceToolHistory })
    }

    @Test func clientBudgetMarkersStripBeforeGLMRender() throws {
        let template = try shippedTemplate()
        let corpus = try goldens()
        let systemCase = try #require(corpus.cases.first { $0.id == "low-unicode-escapes" })
        var request = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(systemCase.request)) as? [String: Any])
        var messages = try #require(request["messages"] as? [[String: Any]])
        let original = try #require(messages[0]["content"] as? String)
        messages[0]["content"] = original + "\n\n<total_tokens>42 tokens left</total_tokens>"
        request["messages"] = messages
        let marked = try normalized(JSONSerialization.data(withJSONObject: request))
        #expect(try render(marked, with: template) == systemCase.rendered)
        let plainCase = try #require(corpus.cases.first { $0.id == "plain-default" })
        let markerOnly = Data(
            #"{"model":"fixture-glm5-not-registered","messages":[{"role":"system","content":"\n\n<total_tokens>7 tokens left</total_tokens>"},{"role":"user","content":"Hello."}]}"#.utf8)
        #expect(try render(try normalized(markerOnly), with: template) == plainCase.rendered)
        let parts = Data(
            #"{"model":"fixture-glm5-not-registered","messages":[{"role":"system","content":[{"type":"text","text":"Keep literal text."},{"type":"text","text":"<total_tokens>5 tokens left</total_tokens>"}]},{"role":"user","content":"hi"}]}"#.utf8)
        let cleanParts = Data(
            #"{"model":"fixture-glm5-not-registered","messages":[{"role":"system","content":[{"type":"text","text":"Keep literal text."},{"type":"text","text":""}]},{"role":"user","content":"hi"}]}"#.utf8)
        let partsRender = try render(try normalized(parts), with: template)
        #expect(partsRender == (try render(try normalized(cleanParts), with: template)))
        #expect(!partsRender.contains("<total_tokens>"))
    }
}

/// A tokenizer whose rendered generation prompt ends with an open `<think>`.
private struct ThinkFixtureTokenizer: MLXLMCommon.Tokenizer {
    static let open = 154_841
    static let close = 154_842
    static let prompt = [7, 8, open]
    var rendered = prompt
    var hasThinkTokens = true

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.compactMap(convertIdToToken).joined()
    }
    func convertTokenToId(_ token: String) -> Int? {
        guard hasThinkTokens else { return nil }
        return token == "<think>" ? Self.open : token == "</think>" ? Self.close : nil
    }
    func convertIdToToken(_ id: Int) -> String? {
        id == Self.open ? "<think>" : id == Self.close ? "</think>" : nil
    }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { rendered }
    func applyChatTemplate(
        messages: [[String: any Sendable]], chatTemplate: String,
        tools: [[String: any Sendable]]?, additionalContext: [String: any Sendable]?
    ) throws -> [Int] { rendered }
}
