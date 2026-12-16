// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Qwen4 requests with a small output limit can render no thinking")
struct Qwen4SmallLimitThinkingDefaultTests {
    static let qwen4Types = ["qwen4_moe", "qwen4_moe_text"]

    static func request(maxTokens: Int?) -> OpenAIChatCompletionRequest {
        var request = OpenAIChatCompletionRequest(model: "qwen4-35b-a3b", messages: [.init(role: .user, content: .text("hi"))])
        request.maxTokens = maxTokens
        return request
    }

    static func controls(_ json: String) -> ChatTemplateControls {
        ProviderLoop.extractChatTemplateControls(from: Data(json.utf8))
    }

    static func thinking(_ request: OpenAIChatCompletionRequest, _ json: String, type: String) -> Bool? {
        MultiModelBatchSchedulerEngine.templateAdditionalContext(
            for: request, controls: controls(json), modelType: type)?["enable_thinking"] as? Bool
    }

    // MARK: on by default

    @Test func onByDefaultASmallLimitWithoutAControlRendersNoThinking() {
        #expect(Qwen4SmallLimitThinkingDefault.enabled(in: [:]))
        Qwen4SmallLimitThinkingDefault.$testEnabled.withValue(true) {
            for type in Self.qwen4Types {
                #expect(Self.thinking(Self.request(maxTokens: 64), "{}", type: type) == false, "\(type) 64")
                #expect(Self.thinking(Self.request(maxTokens: 1_024), "{}", type: type) == false, "\(type) at the bound")
                #expect(Self.thinking(Self.request(maxTokens: 1_025), "{}", type: type) == nil, "\(type) above")
                #expect(Self.thinking(Self.request(maxTokens: nil), "{}", type: type) == nil, "\(type) no limit")
            }
        }
    }

    @Test func everyExplicitThinkingControlKeepsItsMeaning() {
        Qwen4SmallLimitThinkingDefault.$testEnabled.withValue(true) {
            for type in Self.qwen4Types {
                let small = Self.request(maxTokens: 64)
                for json in [#"{"enable_thinking": true}"#, #"{"chat_template_kwargs": {"enable_thinking": true}}"#] {
                    #expect(Self.thinking(small, json, type: type) == true, "\(type) \(json)")
                }
                #expect(Self.thinking(small, #"{"reasoning_effort": "high"}"#, type: type) != false, "\(type) effort")
                #expect(Self.thinking(small, #"{"reasoning_effort": "none"}"#, type: type) == false, "\(type) none")
                #expect(Self.thinking(small, #"{"reasoning": {"max_tokens": 512}}"#, type: type) != false, "\(type) budget")
                var nested = small
                nested.reasoning = .init(enabled: true)
                #expect(Self.thinking(nested, "{}", type: type) == true, "\(type) nested")
            }
        }
    }

    @Test(arguments: [true, false])
    func plannedOutputLimitMatchesSidecar(aliasEnabled: Bool) throws {
        let plan = RemotePrefixCacheContext(cacheScope: "account", cacheReceiptNonce: "attempt", repeatedPrefixTokens: 512)
        let cold = RemotePrefixCacheContext(cacheScope: nil, cacheReceiptNonce: nil)
        let cases: [(fields: String, planner: Int, rollback: Int?)] = [
            (#""max_tokens":2048,"max_completion_tokens":128"#, 128, 2048),
            (#""max_completion_tokens":128,"max_tokens":2048"#, 128, 2048),
            (#""max_tokens":2048"#, 2048, 2048),
            (#""max_completion_tokens":128"#, 128, nil),
            (#""max_tokens":128,"max_completion_tokens":2048"#, 128, 128),
            (#""max_tokens":512,"max_completion_tokens":128"#, 128, 512),
            (#""max_tokens":2048,"max_completion_tokens":128,"enable_thinking":true"#, 128, 2048),
            (#""max_tokens":2048,"max_completion_tokens":0"#, 2048, 2048),
        ]
        try MaxCompletionTokens.$override.withValue(aliasEnabled) {
            for item in cases {
                let body = #"{"model":"qwen4-35b-a3b","messages":[{"role":"user","content":"hi"}],\#(item.fields)}"#
                let inbound = try ProviderLoop.decodeInboundChatRequest(Data(body.utf8))
                let controls = inbound.extensions.templateControls.servingCoordinatorRequest(planned: true)
                let provider = aliasEnabled ? item.planner : item.rollback
                #expect(inbound.request.maxTokens == provider, "\(item.fields)")
                for type in Self.qwen4Types {
                    let result = controls.compatiblePlan(plan, for: inbound.request, modelType: type,
                        maxCompletionTokens: inbound.extensions.maxCompletionTokens)
                    #expect(result == (provider == item.planner ? plan : cold), "\(item.fields)")
                }
            }
        }
    }

    @Test func coordinatorPlannedRequestsKeepAnswerFirst() {
        Qwen4SmallLimitThinkingDefault.$testEnabled.withValue(true) {
            for type in Self.qwen4Types {
                let small = Self.request(maxTokens: 64)
                let planned = Self.controls("{}").servingCoordinatorRequest(planned: true)
                let plan = RemotePrefixCacheContext(cacheScope: "account", cacheReceiptNonce: "attempt", repeatedPrefixTokens: 512)
                #expect(planned.compatiblePlan(plan, for: small, modelType: type) == plan)
                Qwen4SmallLimitThinkingDefault.$testEnabled.withValue(false) {
                    let cold = planned.compatiblePlan(plan, for: small, modelType: type)
                    #expect(!cold.cacheEnabled && cold.receiptNonce == nil && cold.donationDemand == nil)
                }
                #expect(planned.compatiblePlan(plan, for: Self.request(maxTokens: 1025), modelType: type) == plan)
                #expect(Self.controls(#"{"enable_thinking":true}"#).compatiblePlan(plan, for: small, modelType: type) == plan)
                let unplanned = Self.controls("{}").servingCoordinatorRequest(planned: false)
                let plannedThinking = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                    for: small, controls: planned, modelType: type)?["enable_thinking"] as? Bool
                let unplannedThinking = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                    for: small, controls: unplanned, modelType: type)?["enable_thinking"] as? Bool
                #expect(plannedThinking == false)
                #expect(unplannedThinking == false, "\(type) unplanned keeps small-limit default")
                // Explicit caller controls still take effect on planned requests.
                let explicitOff = Self.controls(#"{"enable_thinking": false}"#).servingCoordinatorRequest(planned: true)
                let explicitResult = MultiModelBatchSchedulerEngine.templateAdditionalContext(
                    for: small, controls: explicitOff, modelType: type)?["enable_thinking"] as? Bool
                #expect(explicitResult == false, "\(type) explicit false honored on planned")
            }
        }
    }

    @Test func otherModelTypesAreUnchanged() {
        Qwen4SmallLimitThinkingDefault.$testEnabled.withValue(true) {
            for type in ["qwen4_exp", "qwen4_exp_text", "qwen3_5_moe", "gemma4", "glm5_next", "mimo_v2"] {
                let small = Self.thinking(Self.request(maxTokens: 64), "{}", type: type)
                let none = Self.thinking(Self.request(maxTokens: nil), "{}", type: type)
                #expect(small == none, "\(type)")
            }
        }
    }

    // MARK: the switch

    @Test func anOffWordKeepsTheModelsDefaultThinking() {
        let key = Qwen4SmallLimitThinkingDefault.environmentKey
        for off in ["0", "off", " FALSE ", "no"] {
            #expect(!Qwen4SmallLimitThinkingDefault.enabled(in: [key: off]), "\(off)")
        }
        for on in ["", "1", "on", "yes", "512", "abc"] {
            #expect(Qwen4SmallLimitThinkingDefault.enabled(in: [key: on]), "\(on)")
        }
        Qwen4SmallLimitThinkingDefault.$testEnabled.withValue(false) {
            for type in Self.qwen4Types {
                #expect(Self.thinking(Self.request(maxTokens: 64), "{}", type: type) == nil, "\(type) off")
            }
        }
    }

    @Test func appliesOnlyToQwen4WithALimitAtOrBelowTheBound() {
        for type in Self.qwen4Types {
            #expect(Qwen4SmallLimitThinkingDefault.applies(modelType: type, maxTokens: 1_024, enabled: true))
            #expect(!Qwen4SmallLimitThinkingDefault.applies(modelType: type, maxTokens: 1_025, enabled: true))
            #expect(!Qwen4SmallLimitThinkingDefault.applies(modelType: type, maxTokens: 0, enabled: true))
            #expect(!Qwen4SmallLimitThinkingDefault.applies(modelType: type, maxTokens: nil, enabled: true))
            #expect(!Qwen4SmallLimitThinkingDefault.applies(modelType: type, maxTokens: 50, enabled: false))
        }
        #expect(!Qwen4SmallLimitThinkingDefault.applies(modelType: "qwen4_exp", maxTokens: 50, enabled: true))
        #expect(!Qwen4SmallLimitThinkingDefault.applies(modelType: nil, maxTokens: 50, enabled: true))
    }

    /// A reviewed switch: its off value reaches an installed service, nothing
    /// else does, and neither its off value nor `1` costs a reviewed serving
    /// profile (any other `DARKBLOOM_QWEN4_*` key would).
    @Test func theSwitchIsAReviewedKillSwitch() {
        let key = Qwen4SmallLimitThinkingDefault.environmentKey
        let entry = Qwen4KillSwitches.byKey[key]
        #expect(entry?.restore == .offWord)
        #expect(entry?.onByDefault == true)
        #expect(entry?.changesCapacity == false)
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"], qwen4ResidencyProjected: false)[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], qwen4ResidencyProjected: false)[key] == nil)
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "0"]))
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "1"]))
    }
}
