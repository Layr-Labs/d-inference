// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLLM
import MLXLMCommon
import MLXVLM
import Testing

@testable import ProviderCore

/// Engine steps started while a load reads its weights: the same results as
/// at the end of the load, and only for exactly what the build asks for.
@Suite(.serialized) struct EarlyEnginePreparationTests {
    init() {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    /// A child that writes a line for each launch.
    private struct Child {
        let directory: URL
        var executable: URL { directory.appendingPathComponent("darkbloom") }
        private var launches: URL { directory.appendingPathComponent("launches") }

        /// The first launch exits with `first`, every later one with `later`.
        init(first: Int = 0, later: Int = 0) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("early-preparation-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("""
                #!/bin/bash
                echo run >> "\(launches.path)"
                [ "$(wc -l < "\(launches.path)")" -gt 1 ] || exit \(first)
                exit \(later)
                """.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        var count: Int {
            ((try? String(contentsOf: launches, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private func kind(kvHeads: Int = 8) -> CBv2LayerKind {
        CBv2LayerKind(attention: .full, hasSinks: true, headDim: 64, kvHeads: kvHeads, queryHeads: 64)
    }

    @Test func theBuildUsesTheEarlyKernelTestOnce() throws {
        let child = try Child()
        defer { child.remove() }
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        PagedKernelPreflight.waitForEarly()
        #expect(child.count == 1)
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: child.executable)
        #expect(child.count == 1)
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: child.executable)
        #expect(child.count == 2)
    }

    @Test func anotherTestOrExecutableIsRunInFull() throws {
        let child = try Child(), other = try Child()
        defer {
            child.remove()
            other.remove()
        }
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        PagedKernelPreflight.waitForEarly()
        try PagedKernelPreflight.run(layerKinds: [kind(kvHeads: 4)], executableURL: child.executable)
        #expect(child.count == 2)
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        PagedKernelPreflight.waitForEarly()
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: other.executable)
        #expect(child.count == 3 && other.count == 1)
    }

    @Test func aTestThatFailedEarlyIsRunAgain() throws {
        let child = try Child(first: 7)
        defer { child.remove() }
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: child.executable)
        #expect(child.count == 2)
    }

    private static let gemmaID = "gemma-4-26b-qat-4bit"

    private func gemmaText() throws -> Gemma4TextModel {
        Gemma4TextModel(try JSONDecoder().decode(MLXLLM.Gemma4TextConfiguration.self, from: Data("""
            {"model_type": "gemma4_text", "hidden_size": 64, "num_hidden_layers": 2, "intermediate_size": 128,
             "num_attention_heads": 4, "head_dim": 64, "global_head_dim": 64, "vocab_size": 128,
             "vocab_size_per_layer_input": 128, "num_key_value_heads": 2, "num_kv_shared_layers": 0,
             "hidden_size_per_layer_input": 32, "sliding_window": 16, "sliding_window_pattern": 2,
             "max_position_embeddings": 2048, "use_double_wide_mlp": false}
            """.utf8)))
    }

    private func earlyLayers(
        _ model: any LanguageModel, _ modelID: String, _ modelType: String?, _ environment: [String: String] = [:]
    ) -> [CBv2LayerKind]? {
        EarlyEnginePreparation.kernelTestLayerKinds(
            for: model, modelID: modelID, modelType: modelType, environment: environment)
    }

    /// A Gemma load holds the image wrapper, which has no layers of its own:
    /// the early test must be the text model's, which the engine build runs.
    @Test func gemmasEarlyTestIsTheOneHerBuildAsksFor() throws {
        let wrapper = try gemmaMediaPrepStreamWrapper()
        #expect(EngineV2Factory.cbv2LayerKinds(model: wrapper) == nil)
        let served = try EngineV2Factory.directServingModel(model: wrapper, isVLM: true)
        let build = try #require(EngineV2Factory.cbv2LayerKinds(model: served))
        #expect(earlyLayers(wrapper, Self.gemmaID, "gemma4") == build)
        let text = try gemmaText()
        #expect(earlyLayers(text, Self.gemmaID, "gemma4") == EngineV2Factory.cbv2LayerKinds(model: text))
    }

    @Test func inklingsEarlyTestIsTheOneHerBuildAsksFor() throws {
        let model = Inkling2Model(try JSONDecoder().decode(Inkling2Configuration.self, from: Data("""
            {"model_type": "inkling2_loop", "text_config": {
             "hidden_size": 128, "num_hidden_layers": 6, "vocab_size": 64, "unpadded_vocab_size": 60,
             "num_attention_heads": 2, "num_key_value_heads": 1, "head_dim": 64, "d_rel": 4, "rel_extent": 24,
             "log_scaling_n_floor": 8, "log_scaling_alpha": 0.5, "qk_l2_clip_threshold": 8.0,
             "rel_l2_clip_threshold": 2.0, "local_layer_ids": [0, 2, 4], "sconv_kernel_size": 4,
             "final_logit_softcapping": 30.0, "sliding_window_size": 24, "n_layers_per_attn_res_block": 2,
             "n_routed_experts": 8, "num_experts_per_tok": 2, "intermediate_size": 32,
             "loop_config": {"core_start": 2, "core_end": 4, "num_passes": 3, "gate_rank": 8}}}
            """.utf8)))
        let layers = try #require(EngineV2Factory.cbv2LayerKinds(model: model))
        #expect(earlyLayers(model, "thinkingmachines/Inkling-2-Mini", "inkling2_loop") == layers)
        #expect(earlyLayers(model, "another/Inkling", "inkling2_loop") == nil)
    }

    @Test func qwen4sEarlyTestIsUnchanged() throws {
        for type in ["qwen4_moe", "qwen4_moe_text"] {
            let model = Qwen4ExpTextModel(Qwen4DecodeStepsDefaultTests.tinyText(modelType: "qwen4_moe_text"))
            let layers = try #require(EngineV2Factory.cbv2LayerKinds(model: model))
            #expect(earlyLayers(model, "qwen4-35b-a3b", type) == layers)
            #expect(earlyLayers(model, "another-name", type) == layers)
        }
    }

    @Test func noEarlyTestWhereTheBuildAsksForNoneOrAnother() throws {
        let gemma = try gemmaMediaPrepStreamWrapper()
        // Another Gemma keeps contiguous KV by default.
        #expect(earlyLayers(gemma, "gemma-4-31b", "gemma4") == nil)
        #expect(earlyLayers(gemma, Self.gemmaID, "gpt_oss") == nil)
        #expect(earlyLayers(gemma, Self.gemmaID, nil) == nil)
        for environment in [
            [EarlyEnginePreparation.environmentKey: "0"], [EngineV2KVBackendPolicy.killSwitchEnvKey: "0"],
            [EngineV2KVQuantizationPolicy.environmentKey: "balanced"],
        ] {
            #expect(earlyLayers(gemma, Self.gemmaID, "gemma4", environment) == nil, "\(environment)")
        }
    }

    /// The early start changes when the test runs, not what its failure means:
    /// a Gemma that asked for paged KV is refused, one on automatic falls back
    /// to contiguous KV with the reason.
    @Test func aFailingKernelTestStillKeepsGemmaOffPagedKV() throws {
        let model = try gemmaText()
        let layers = try #require(earlyLayers(model, Self.gemmaID, "gemma4"))
        func prepare(_ selection: EngineV2KVBackendSelection, _ child: Child) throws
            -> EngineV2Factory.ProductionBackendPreparation
        {
            PagedKernelPreflight.startEarly(layerKinds: layers, executableURL: child.executable)
            PagedKernelPreflight.waitForEarly()
            return try EngineV2Factory.prepareProductionBackend(
                model: model, modelID: Self.gemmaID, kvBytesCapacity: 8 << 20, maxConcurrentRequests: 2,
                kvBackend: selection, maxContextLength: 2048,
                environment: [KVBackendGuardStore.pathEnvKey: "/dev/null",
                              EngineV2KVQuantizationPolicy.environmentKey: "native"],
                pagedPreflightOverride: { try PagedKernelPreflight.run(layerKinds: $0, executableURL: child.executable) })
        }
        let refused = try Child(first: 7, later: 7), degraded = try Child(first: 7, later: 7), good = try Child()
        defer { [refused, degraded, good].forEach { $0.remove() } }
        #expect(throws: EngineV2ProductionError.self) { _ = try prepare(.paged, refused) }
        #expect(refused.count == 2)
        let fallback = try prepare(.auto, degraded)
        #expect(fallback.kind == .contiguous && fallback.fallbackReason?.hasPrefix("kernel_preflight:") == true)
        #expect(degraded.count == 2)
        #expect(try prepare(.auto, good).kind == .paged)
        #expect(good.count == 1)
    }

    @Test func aLoadThatEndsLeavesNoTestBehind() throws {
        let child = try Child()
        defer { child.remove() }
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        PagedKernelPreflight.waitForEarly()
        PagedKernelPreflight.dropEarly()
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: child.executable)
        #expect(child.count == 2)
    }

    @Test func thePreparedVocabularyIsTheOneBuiltOnDemand() async throws {
        let checkpoint = try TinyModelCheckpoint(seed: 53)
        defer { checkpoint.remove() }
        let directory = checkpoint.snapshotsDirectory.appendingPathComponent(checkpoint.revision)
        func vocabulary(prepared: Bool) async throws -> ByteLevelDetokenizationVocabulary {
            var loader = LocalTokenizerLoader(environment: [:])
            loader.preparesByteVocabulary = prepared
            let tokenizer = try #require(
                try await loader.load(from: directory) as? any ByteLevelDetokenizationProviding)
            let first = try #require(tokenizer.byteLevelDetokenizationVocabulary())
            let second = try #require(tokenizer.byteLevelDetokenizationVocabulary())
            #expect(String(reflecting: first) == String(reflecting: second))
            return first
        }
        let (early, onDemand) = (try await vocabulary(prepared: true), try await vocabulary(prepared: false))
        #expect(early.singleByteTokenIDs == onDemand.singleByteTokenIDs)
        #expect(String(reflecting: early) == String(reflecting: onDemand))
    }

    @Test func onlyZeroTurnsItOff() {
        let key = "DARKBLOOM_EARLY_ENGINE_PREPARATION"
        #expect(!EarlyEnginePreparation.isEnabled(environment: [key: "0"]))
        #expect(EarlyEnginePreparation.isEnabled(environment: [key: "1"]))
        #expect(EarlyEnginePreparation.isEnabled(environment: [:]))
    }
}
