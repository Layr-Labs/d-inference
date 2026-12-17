// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B's stop-string MTP rows (`SDKFeatureDefaults`,
/// `qwen4StopStringMTPModelTypes`): on by model type under its own switch
/// `DARKBLOOM_QWEN4_MTP_STOP_STRINGS`; the process-wide
/// `DARKBLOOM_MTP_STOP_STRING_ROWS` still wins inside the SDK. Every other
/// model is unchanged. Token-exactness of a stop-string row against the
/// MTP-off engine is the SDK's own suite (`CBv2MTPStopStringEngineTests`:
/// stopStringRowsMatchTheMTPOffEngine, matchOnTheLastTokenEndsStop, …); the
/// real-model identity is the conformance slot's gate.
@Suite("Qwen4 stop-string MTP default")
struct Qwen4StopStringMTPDefaultTests {
    static let a3b = "EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp"
    static let key = SDKFeatureDefaults.qwen4StopStringMTPKey

    private func apply(modelId: String = Self.a3b, modelType: String? = "qwen4_moe", qwen4: String? = nil,
                       processEnvironment: [String: String] = [:]) -> CBv2MTPConfig {
        var environment: [String: String] = [:]
        environment[Self.key] = qwen4
        var config = CBv2MTPConfig(enabled: true)
        SDKFeatureDefaults.applyMTPDefaults(to: &config, modelId: modelId, environment: environment,
                                            processEnvironment: processEnvironment, modelType: modelType)
        return config
    }

    @Test func qwen4TypesAreOnByDefault() {
        #expect(apply().stopStringSpeculation)
        #expect(apply(modelType: "qwen4_moe_text").stopStringSpeculation)
        #expect(apply(modelType: " QWEN4_MOE ").stopStringSpeculation)
        for value in ["", "1", "on", "2"] {
            #expect(apply(qwen4: value).stopStringSpeculation, "qwen4=\(value.debugDescription)")
        }
    }

    @Test func theQwen4SwitchTurnsItOffInEitherEnvironment() {
        for word in ["0", "off", " OFF ", "false", "no"] {
            #expect(!apply(qwen4: word).stopStringSpeculation, "slot \(word)")
            #expect(!apply(processEnvironment: [Self.key: word]).stopStringSpeculation, "process \(word)")
        }
    }

    /// By model type only: Flash-Next and every other family are unchanged,
    /// and the Qwen4 switch never touches Gemma 4 QAT or Inkling 2.
    @Test func otherModelsAreUnchanged() {
        for type in ["qwen4_exp", "qwen4_exp_text", "qwen3_5_moe", "qwen3_5", "nemotron_h", nil] as [String?] {
            #expect(!apply(modelId: "some/other-build", modelType: type).stopStringSpeculation, "\(String(describing: type))")
        }
        for id in ["gemma-4-26b-qat-4bit", "thinkingmachines/Inkling-2-Mini"] {
            #expect(apply(modelId: id, modelType: nil, qwen4: "0").stopStringSpeculation, "\(id) keeps its opt-in")
        }
    }

    @Test func theSwitchIsAReviewedQwen4Kill() throws {
        let entry = try #require(Qwen4KillSwitches.byKey[Self.key])
        #expect(entry.restore == .offWord && entry.onByDefault && !entry.changesCapacity)
        for value in ["0", "off", "false", "no"] {
            #expect(KillSwitchForwardingTests.forwarded(Self.key, value) == value, "\(value)")
        }
        for value in ["1", "on", ""] {
            #expect(KillSwitchForwardingTests.forwarded(Self.key, value) == nil, "\(value)")
        }
    }
}
