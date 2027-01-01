// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// `DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL` reaches an installed service at any
/// non-empty value, so `0` rolls a profile's value back, and only the
/// Qwen4-35B-A3B slot acts on it.
@Suite("Arrival-order prefill switch")
struct ArrivalOrderPrefillSwitchTests {
    static let key = "DARKBLOOM_CBV2_ARRIVAL_ORDER_PREFILL"

    static func forwarded(_ key: String, _ value: String) -> String? {
        LaunchAgent.passthroughEnvironment(
            from: [key: value], injected: [], qwen4ResidencyProjected: false)[key]
    }

    @Test func theSwitchAndItsRollbackReachTheService() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["0", "1", "8192", "on"] {
            #expect(Self.forwarded(Self.key, value) == value, "\(value)")
        }
        #expect(Self.forwarded(Self.key, "") == nil)
        #expect(Self.forwarded(Self.key + "_TOKENS", "1") == nil)
    }

    /// The memory question for a short prompt is on by default in the SDK;
    /// each off word brings the old one back in an installed service too.
    @Test func theLedgerQuestionsRollbackReachesTheService() {
        let key = "DARKBLOOM_CBV2_ARRIVAL_ORDER_LEDGER_ROOM"
        #expect(CBv2SchedulerConfig().arrivalOrderAsksLedger)
        #expect(SDKFeatureDefaults.shippingSettings[key] == nil)
        for value in ["0", "1", "false", "no", "off"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for value in ["", "OFF", "2", "on"] { #expect(Self.forwarded(key, value) == nil, "\(value)") }
    }

    /// The turns an answer that has just begun gets behind a long prompt are on
    /// by default in the SDK; the off words and other numbers reach a service too.
    @Test func theFirstTurnsSwitchReachesTheService() {
        let key = "DARKBLOOM_CBV2_ARRIVAL_ORDER_FIRST_TURNS"
        #expect(CBv2SchedulerConfig().arrivalOrderFirstTurns == 8)
        #expect(SDKFeatureDefaults.shippingSettings[key] == nil)
        for value in ["0", "false", "no", "off", "1", "2", "12", "32"] {
            #expect(Self.forwarded(key, value) == value, "\(value)")
        }
        for value in ["", "OFF", "33", "-1", "on"] { #expect(Self.forwarded(key, value) == nil, "\(value)") }
    }

    @Test func onlyQwen4A3BReadsTheSwitch() {
        let on = [Self.key: "1"]
        for type in ["qwen4_moe", "qwen4_moe_text", " Qwen4_MoE "] {
            #expect(EngineV2Factory.arrivalOrderShortPromptTokens(modelType: type, environment: on) == 16_384)
            #expect(EngineV2Factory.arrivalOrderShortPromptTokens(modelType: type, environment: [:]) == nil)
            #expect(
                EngineV2Factory.arrivalOrderShortPromptTokens(modelType: type, environment: [Self.key: "0"]) == nil)
        }
        for type in [nil, "", "qwen4_exp", "qwen4_exp_text", "gemma4_text"] as [String?] {
            #expect(EngineV2Factory.arrivalOrderShortPromptTokens(modelType: type, environment: on) == nil)
        }
        // Another model's forecast does not depend on the switch.
        #expect(EngineV2Factory.prefillDeadlineProjectionSupported(environment: on))
    }

    /// The slot's own environment decides, not the process.
    @Test func theLoadedModelsSchedulerTakesItFromItsSlot() {
        let targets = Qwen4DecodeStepsDefaultTests.loadedTargets
        for (label, model) in targets("qwen4_moe_text", "qwen4_moe") {
            for (environment, expected) in [([Self.key: "8192"], 8_192), ([:], nil)] as [([String: String], Int?)] {
                let config = EngineV2Factory.productionSchedulerConfig(
                    maxConcurrentRequests: 8, model: model, environment: environment)
                #expect(config.arrivalOrderShortPromptTokens == expected, "\(label)")
            }
        }
        for (label, model) in targets("qwen4_exp_text", "qwen4_exp") {
            let config = EngineV2Factory.productionSchedulerConfig(
                maxConcurrentRequests: 8, model: model, environment: [Self.key: "1"])
            #expect(config.arrivalOrderShortPromptTokens == nil, "\(label)")
        }
    }
}
