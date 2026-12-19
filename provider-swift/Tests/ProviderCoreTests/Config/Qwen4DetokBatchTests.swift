// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

@Suite("Qwen4 batched detokenization switch")
struct Qwen4DetokBatchTests {
    private static let qwen4Layer = CBv2LayerKind(
        attention: .full, headDim: 256, kvHeads: 2, queryHeads: 16,
        qwen4IndexerCompressRatio: 4)
    private static let otherLayer = CBv2LayerKind(
        attention: .full, headDim: 256, kvHeads: 2, queryHeads: 16)

    @Test func optInRequiresAQwen4TargetAndAnOnWord() {
        let key = Qwen4DetokBatch.environmentKey
        #expect(
            Qwen4DetokBatch.enabled(
                layerKinds: [Self.otherLayer, Self.qwen4Layer], environment: [key: "1"]))
        for value in ["on", "true", " TRUE ", "yes", "Yes"] {
            #expect(
                Qwen4DetokBatch.enabled(
                    layerKinds: [Self.qwen4Layer], environment: [key: value]),
                "\(value)")
        }
        for value in ["0", "off", "false", "no", "", "2", "stages"] {
            #expect(
                !Qwen4DetokBatch.enabled(
                    layerKinds: [Self.qwen4Layer], environment: [key: value]),
                "\(value)")
        }
        #expect(!Qwen4DetokBatch.enabled(layerKinds: [Self.qwen4Layer], environment: [:]))
    }

    @Test func otherModelFamiliesNeverTakeIt() {
        let key = Qwen4DetokBatch.environmentKey
        for value in ["1", "true", "yes", "on"] {
            #expect(
                !Qwen4DetokBatch.enabled(
                    layerKinds: [Self.otherLayer], environment: [key: value]),
                "\(value)")
        }
        #expect(!Qwen4DetokBatch.enabled(layerKinds: [], environment: [key: "1"]))
    }

    @Test func launchAgentForwardsTheSwitch() {
        let key = Qwen4DetokBatch.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }
}
