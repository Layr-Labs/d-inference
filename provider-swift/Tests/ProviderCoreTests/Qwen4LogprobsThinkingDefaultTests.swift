// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Qwen4 logprobs without a thinking control render no thinking")
struct Qwen4LogprobsThinkingDefaultTests {
    static let qwen4Types = ["qwen4_moe", "qwen4_moe_text"]

    static func request() -> OpenAIChatCompletionRequest {
        OpenAIChatCompletionRequest(model: "qwen4-35b-a3b", messages: [.init(role: .user, content: .text("hi"))])
    }

    static func controls(_ json: String) -> ChatTemplateControls {
        ProviderLoop.extractChatTemplateControls(from: Data(json.utf8))
    }

    // MARK: decoding

    @Test func onlyAJSONTrueAsksForLogprobs() {
        #expect(Self.controls(#"{"logprobs": true}"#).logprobsRequested)
        #expect(!Self.controls(#"{"logprobs": false}"#).logprobsRequested)
        #expect(!Self.controls(#"{"logprobs": "true"}"#).logprobsRequested)
        #expect(!Self.controls(#"{"logprobs": 1}"#).logprobsRequested)
        #expect(!Self.controls(#"{}"#).logprobsRequested)
        #expect(!ChatTemplateControls().logprobsRequested)
    }

    @Test func aMalformedLogprobsValueKeepsTheOtherControls() {
        let controls = Self.controls(#"{"logprobs": "yes", "enable_thinking": true, "reasoning_effort": "high"}"#)
        #expect(!controls.logprobsRequested)
        #expect(controls.enableThinking == true)
        #expect(controls.reasoningEffort == "high")
    }

    // MARK: the default

    @Test func logprobsWithoutAThinkingControlRendersNoThinking() {
        for type in Self.qwen4Types {
            let context = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: Self.controls(#"{"logprobs": true, "top_logprobs": 5, "max_tokens": 64}"#),
                modelType: type)
            #expect(context?["enable_thinking"] as? Bool == false, "\(type)")
        }
    }

    @Test func coordinatorPlannedLogprobsKeepsAnswerFirst() {
        for type in Self.qwen4Types {
            let planned = Self.controls(#"{"logprobs": true, "top_logprobs": 5, "max_tokens": 64}"#)
                .servingCoordinatorRequest(planned: true)
            let unplanned = Self.controls(#"{"logprobs": true, "top_logprobs": 5, "max_tokens": 64}"#)
                .servingCoordinatorRequest(planned: false)
            let plannedContext = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: planned, modelType: type)
            let unplannedContext = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: unplanned, modelType: type)
            #expect(plannedContext?["enable_thinking"] as? Bool == false)
            #expect(unplannedContext?["enable_thinking"] as? Bool == false, "\(type) unplanned keeps logprobs default")
            let explicitOff = Self.controls(#"{"logprobs": true, "enable_thinking": false}"#)
                .servingCoordinatorRequest(planned: true)
            let plan = RemotePrefixCacheContext(cacheScope: "account", cacheReceiptNonce: "attempt")
            #expect(planned.compatiblePlan(plan, for: Self.request(), modelType: type) == plan)
            #expect(explicitOff.compatiblePlan(plan, for: Self.request(), modelType: type) == plan)
            let explicitContext = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: explicitOff, modelType: type)
            #expect(explicitContext?["enable_thinking"] as? Bool == false, "\(type) explicit control honored")
        }
    }

    @Test func withoutLogprobsThinkingStaysTheTemplateDefault() {
        for type in Self.qwen4Types {
            let context = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: Self.controls(#"{"max_tokens": 64}"#), modelType: type)
            #expect(context?["enable_thinking"] == nil, "\(type)")
        }
    }

    @Test func everyExplicitThinkingControlKeepsItsMeaning() {
        for type in Self.qwen4Types {
            // Top-level and kwargs booleans.
            for json in [#"{"logprobs": true, "enable_thinking": true}"#,
                         #"{"logprobs": true, "chat_template_kwargs": {"enable_thinking": true}}"#] {
                let context = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                    for: Self.request(), controls: Self.controls(json), modelType: type)
                #expect(context?["enable_thinking"] as? Bool == true, "\(type) \(json)")
            }
            // A reasoning effort above none keeps thinking (OpenRouter's high / 4096 case).
            let effort = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: Self.controls(#"{"logprobs": true, "reasoning_effort": "high"}"#),
                modelType: type)
            #expect(effort?["enable_thinking"] as? Bool != false, "\(type) effort")
            #expect(effort?["reasoning_effort"] != nil, "\(type) effort passes through")
            // reasoning_effort none still turns thinking off, as before.
            let none = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: Self.controls(#"{"logprobs": true, "reasoning_effort": "none"}"#),
                modelType: type)
            #expect(none?["enable_thinking"] as? Bool == false, "\(type) none")
            // Nested reasoning.enabled wins.
            let nested = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: OpenAIChatCompletionRequest(model: "qwen4-35b-a3b",
                    messages: [.init(role: .user, content: .text("hi"))], reasoning: .init(enabled: true)),
                controls: Self.controls(#"{"logprobs": true}"#), modelType: type)
            #expect(nested?["enable_thinking"] as? Bool == true, "\(type) nested")
            // A reasoning budget asks for reasoning.
            let budget = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: Self.controls(#"{"logprobs": true, "reasoning": {"max_tokens": 512}}"#),
                modelType: type)
            #expect(budget?["enable_thinking"] as? Bool != false, "\(type) budget")
        }
    }

    @Test func otherModelTypesAreUnchanged() {
        for type in ["qwen4_exp", "qwen4_exp_text", "qwen3_5_moe", "gemma4", "glm5_next", "nemotron_h_omni", "mimo_v2"] {
            let with = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: Self.controls(#"{"logprobs": true}"#), modelType: type)
            let without = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                for: Self.request(), controls: Self.controls(#"{}"#), modelType: type)
            #expect(with?["enable_thinking"] as? Bool == without?["enable_thinking"] as? Bool, "\(type)")
        }
    }

    // MARK: the switch

    @Test func theSwitchReadsLikeTheOtherKills() {
        #expect(Qwen4LogprobsThinkingDefault.enabled(in: [:]))
        #expect(Qwen4LogprobsThinkingDefault.enabled(in: [Qwen4LogprobsThinkingDefault.environmentKey: "1"]))
        #expect(Qwen4LogprobsThinkingDefault.enabled(in: [Qwen4LogprobsThinkingDefault.environmentKey: "yes"]))
        for off in ["0", "false", "no", "off", " OFF ", "False"] {
            #expect(!Qwen4LogprobsThinkingDefault.enabled(in: [Qwen4LogprobsThinkingDefault.environmentKey: off]), "\(off)")
        }
    }

    @Test func appliesOnlyToQwen4AndOnlyWhenOn() {
        for type in Self.qwen4Types {
            #expect(Qwen4LogprobsThinkingDefault.applies(modelType: type, enabled: true))
            #expect(!Qwen4LogprobsThinkingDefault.applies(modelType: type, enabled: false))
        }
        #expect(!Qwen4LogprobsThinkingDefault.applies(modelType: nil, enabled: true))
        #expect(!Qwen4LogprobsThinkingDefault.applies(modelType: "qwen4_exp", enabled: true))
    }
}
