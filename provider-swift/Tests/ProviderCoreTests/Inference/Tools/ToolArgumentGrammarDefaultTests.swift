// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

/// `DARKBLOOM_TOOL_ARGUMENT_GRAMMAR` unset holds Qwen4-35B-A3B's call frames
/// (`qwen4_moe`, `qwen4_moe_text`) and no other model's. `0` restores today's
/// behaviour for Qwen4 too; `1` keeps its meaning: every supported type.
@Suite("Tool-call argument grammar: the Qwen4 default")
struct ToolArgumentGrammarDefaultTests {
    private typealias F = StrictToolFixture
    static let key = ToolArgumentGrammar.environmentKey
    static let unset = ToolArgumentGrammar.setting(environment: [:])
    /// The types held unset, and those that are not: Qwen 3.5/3.6/3.8, Flash-Next,
    /// Nemotron 3.5, Gemma 4, MiMo, GPT-OSS.
    static let qwen4 = ["qwen4_moe", "qwen4_moe_text", " QWEN4_MOE "]
    static let others = ["qwen3_5", "qwen3_5_moe", "qwen4_exp", "qwen4_exp_text", "nemotron_h", "gemma4",
                         "mimo_v2", "gpt_oss"]

    @Test func unsetHoldsQwen4Only() {
        for type in Self.qwen4 {
            #expect(ToolArgumentGrammar.covers(modelType: type, setting: Self.unset), "\(type)")
        }
        for type in Self.others {
            #expect(!ToolArgumentGrammar.covers(modelType: type, setting: Self.unset), "\(type)")
        }
        #expect(!ToolArgumentGrammar.covers(modelType: nil, setting: Self.unset))
    }

    @Test func anExplicitValueDecidesBothWays() {
        for off in ["0", "off", "false", "no"] {
            let setting = ToolArgumentGrammar.setting(environment: [Self.key: off])
            for type in Self.qwen4 + Self.others {
                #expect(!ToolArgumentGrammar.covers(modelType: type, setting: setting), "\(off) \(type)")
            }
        }
        for on in ["1", "on", "true", "yes"] {
            let setting = ToolArgumentGrammar.setting(environment: [Self.key: on])
            for type in Self.qwen4 + ["qwen3_5", "qwen3_5_moe", "qwen4_exp", "nemotron_h"] {
                #expect(ToolArgumentGrammar.covers(modelType: type, setting: setting), "\(on) \(type)")
            }
            for type in ["gemma4", "mimo_v2", "gpt_oss"] {
                #expect(!ToolArgumentGrammar.covers(modelType: type, setting: setting), "\(on) \(type)")
            }
        }
        // A list still names exactly its types, Qwen4 included or not.
        #expect(!ToolArgumentGrammar.covers(modelType: "qwen4_moe",
            setting: ToolArgumentGrammar.setting(environment: [Self.key: "qwen3_5_moe"])))
    }

    /// Where the call grammar is built: unset, a Qwen4 `auto` request is held
    /// and a Qwen 3.5 one is not; `0` leaves Qwen4's unconstrained, as before.
    @Test func theDefaultReachesTheCallGrammar() throws {
        let body = F.body(tools: ToolArgumentGrammarTests.tools)
        #expect(try ToolArgumentGrammarTests.constraint(body, argumentGrammar: Self.unset) != nil)
        #expect(try ToolArgumentGrammarTests.constraint(body, modelType: "qwen4_moe_text",
                                                        argumentGrammar: Self.unset) != nil)
        #expect(try ToolArgumentGrammarTests.constraint(body, modelType: "qwen3_5_moe",
                                                        argumentGrammar: Self.unset) == nil)
        #expect(try ToolArgumentGrammarTests.constraint(body,
            argumentGrammar: ToolArgumentGrammar.setting(environment: [Self.key: "0"])) == nil)
    }

    /// The MTP default that follows the grammar (constraint spans: held rows
    /// draft outside call frames) follows the Qwen4 default too.
    @Test func theSlotDefaultsFollowIt() {
        func spans(_ modelType: String, _ setting: ToolArgumentGrammar.Setting) -> Bool {
            var config = CBv2MTPConfig(enabled: true)
            let on = SDKFeatureDefaults.applyMTPDefaults(to: &config, modelId: "test/model", environment: [:],
                processEnvironment: [:], modelType: modelType, argumentGrammar: setting)
            return on.contains(SDKFeatureDefaults.constraintSpansKey) && config.freeSpanSpeculation
        }
        #expect(spans("qwen4_moe", Self.unset))
        #expect(!spans("qwen3_5_moe", Self.unset))
        #expect(!spans("qwen4_moe", ToolArgumentGrammar.setting(environment: [Self.key: "0"])))
    }

    /// An installed service gets the operator's value either way; unset writes
    /// nothing, so the service takes the default.
    @Test func theSettingIsForwardedToTheService() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["0", "off", "1", "on", "qwen3_5_moe"] {
            let forwarded = LaunchAgent.passthroughEnvironment(from: [Self.key: value], injected: [],
                                                               qwen4ResidencyProjected: false)
            #expect(forwarded[Self.key] == value, "\(value)")
        }
        let unsetForwarded = LaunchAgent.passthroughEnvironment(from: [:], injected: [],
                                                                qwen4ResidencyProjected: false)
        #expect(unsetForwarded[Self.key] == nil)
    }
}
