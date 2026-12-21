// Copyright © 2026 Eigen Labs.
// Production prompt geometry: Gemma 4 takes the wide plain chunk, its
// bidirectional media keeps the SDK chunk, every other family keeps the SDK
// geometry, and explicit overrides roll back or opt in without changing what
// the paged pool is sized from. Gemma 4 also holds decode-only steps after
// each chunk while other requests decode.

import Foundation
import MLX
import MLXLLM
import Testing

@testable import MLXLMCommon
@testable import ProviderCore

private func decodeGeometryConfig<T: Decodable>(_ json: [String: Any]) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json))
}

/// The published attention shape and window over four small layers.
private func geometryMuseGlimmer() throws -> MuseGlimmerTextModel {
    MuseGlimmerTextModel(try decodeGeometryConfig([
        "hidden_size": 64, "num_hidden_layers": 4, "num_attention_heads": 32,
        "num_key_value_heads": 2, "head_dim": 128, "intermediate_size": 128,
        "sliding_window": 2048, "vocab_size": 96, "rope_parameters": ["rope_theta": 500000.0],
    ]))
}

private func geometryGPTOSS() throws -> GPTOSSModel {
    GPTOSSModel(try decodeGeometryConfig([
        "model_type": "gpt_oss", "num_hidden_layers": 2, "num_local_experts": 4,
        "num_experts_per_tok": 2, "vocab_size": 128, "rms_norm_eps": 1e-5,
        "hidden_size": 64, "intermediate_size": 64, "head_dim": 64,
        "num_attention_heads": 4, "num_key_value_heads": 2, "sliding_window": 32,
    ]))
}

private func qwenTextConfig(moe: Bool) -> [String: Any] {
    var text: [String: Any] = [
        "model_type": moe ? "qwen3_5_moe_text" : "qwen3_5_text", "hidden_size": 64,
        "num_hidden_layers": 2, "intermediate_size": moe ? 32 : 64, "num_attention_heads": 1,
        "num_key_value_heads": 1, "head_dim": 64, "linear_num_value_heads": 1,
        "linear_num_key_heads": 1, "linear_key_head_dim": 64, "linear_value_head_dim": 64,
        "linear_conv_kernel_dim": 4, "full_attention_interval": 2, "vocab_size": 64,
    ]
    if moe {
        text.merge([
            "num_experts": 4, "num_experts_per_tok": 2, "moe_intermediate_size": 32,
            "shared_expert_intermediate_size": 32, "norm_topk_prob": true,
        ]) { _, new in new }
    }
    return ["model_type": moe ? "qwen3_5_moe" : "qwen3_5", "text_config": text]
}

private func geometryDenseQwen() throws -> Qwen35Model {
    Qwen35Model(try decodeGeometryConfig(qwenTextConfig(moe: false)) as Qwen35Configuration)
}

private func geometryMoEQwen() throws -> Qwen35MoEModel {
    Qwen35MoEModel(try decodeGeometryConfig(qwenTextConfig(moe: true)) as Qwen35Configuration)
}

/// Qwen 3.5's rollback of its four decode-only steps between chunks
/// (`EngineV2Factory.productionSchedulerConfig`).
private let qwen35InterleaveKey = "DARKBLOOM_QWEN35_DECODE_INTERLEAVE"

/// `vision` bidirectional attention lets the tiny text tower serve CBv2 spans.
private func geometryGemma4Text() throws -> Gemma4TextModel {
    Gemma4TextModel(try decodeGeometryConfig([
        "model_type": "gemma4_text", "hidden_size": 64, "num_hidden_layers": 2,
        "intermediate_size": 128, "num_attention_heads": 4, "head_dim": 64,
        "global_head_dim": 64, "vocab_size": 128, "vocab_size_per_layer_input": 128,
        "num_key_value_heads": 2, "num_kv_shared_layers": 0,
        "hidden_size_per_layer_input": 32, "sliding_window": 16,
        "sliding_window_pattern": 2, "max_position_embeddings": 2048,
        "use_double_wide_mlp": false, "use_bidirectional_attention": "vision",
    ]))
}

private typealias Geometry = EngineV2Factory.PrefillGeometry

private let sdk = CBv2SchedulerConfig()

private let rollback = [
    EngineV2Factory.prefillChunkKey: "512", EngineV2Factory.stepTokenBudgetKey: "2048",
]

private let optIn = [
    EngineV2Factory.prefillChunkKey: "2048", EngineV2Factory.stepTokenBudgetKey: "4096",
]

private func geometry(
    _ model: (any LanguageModel)?, _ environment: [String: String] = [:]
) -> Geometry {
    EngineV2Factory.prefillGeometry(model: model, environment: environment)
}

private func wide(stripe: Int?) -> Geometry {
    Geometry(
        prefillChunkTokens: 2048, maxBatchedTokensPerStep: 4096, soloPrefillStripeTokens: stripe,
        bidirectionalMediaPrefillChunkCeiling: sdk.prefillChunkSize)
}

private func sdkGeometry(stripe: Int?) -> Geometry {
    Geometry(
        prefillChunkTokens: sdk.prefillChunkSize, maxBatchedTokensPerStep: sdk.maxBatchedTokensPerStep,
        soloPrefillStripeTokens: stripe, bidirectionalMediaPrefillChunkCeiling: nil)
}

@Suite("Production prefill geometry")
struct EngineV2PrefillGeometryTests {
    @Test func qwen4MoEStripePolicySupportsBothReleaseGrids() {
        #expect(EngineV2Factory.defaultQwen4MoESoloPrefillStripeTokens == 4096)
        let key = EngineV2Factory.qwen4A3BStripeKey
        for width in [2048, 4096] {
            let environment = LaunchAgent.passthroughEnvironment(from: [key: String(width)])
            #expect(EngineV2Factory.qwen4A3BStripeOverride(
                modelType: "qwen4_moe_text", environment: environment) == String(width))
            #expect(EngineV2Factory.qwen4A3BStripeOverride(modelType: "qwen4_exp", environment: environment) == nil)
        }
    }

    @Test("only Gemma 4 takes the wide chunk by default")
    func gemmaUsesWideChunk() throws {
        #expect(geometry(try geometryGemma4Text()) == wide(stripe: nil))
    }

    @Test("every other family keeps the SDK geometry and its armed stripe")
    func otherFamiliesKeepSDKGeometry() throws {
        // GPT-OSS and dense Qwen measured faster with the wide chunk, but their
        // activation peaks rose further above their floors at 8 x 32k.
        let models: [(any LanguageModel)?] = [nil, try geometryMoEQwen(), try geometryGPTOSS()]
        for model in models {
            let name = model.map { String(describing: type(of: $0)) } ?? "nil"
            #expect(geometry(model) == sdkGeometry(stripe: EngineV2Factory.defaultSoloPrefillStripeTokens),
                "\(name)")
        }
        #expect(geometry(try geometryDenseQwen())
            == sdkGeometry(stripe: EngineV2Factory.defaultDenseQwenSoloPrefillStripeTokens))
    }

    /// The SDK cuts Muse Glimmer's prompts on its 1,024-token grid, which is
    /// also its checkpoint capture stride; the stripe sizes the paged pool's
    /// prompt write to one cell. Off-grid settings resolve here as for any
    /// model, and the load refuses them (`MuseGlimmerPrefillGridTests`).
    @Test("Muse Glimmer's stripe ends a range on every checkpoint stride point")
    func museGlimmerStripe() throws {
        let glimmer = try geometryMuseGlimmer()
        #expect(EngineV2Factory.museGlimmerSoloPrefillStripeTokens == 1024)
        #expect(geometry(glimmer) == sdkGeometry(stripe: EngineV2Factory.museGlimmerSoloPrefillStripeTokens))
        let config = EngineV2Factory.productionSchedulerConfig(
            maxConcurrentRequests: 8, model: glimmer, environment: [:])
        #expect(config.soloPrefillStripeTokens == 1024)
        // The pool sizes window rings from max(chunk, stripe): still below the window.
        let resolved = geometry(glimmer)
        #expect(max(resolved.prefillChunkTokens, resolved.soloPrefillStripeTokens ?? 0) < 2048)
        // An explicit stripe still wins, and the rollback restores the SDK chunk.
        #expect(geometry(glimmer, [EngineV2Factory.soloPrefillStripeKey: "2048"]).soloPrefillStripeTokens == 2048)
        #expect(geometry(glimmer, [EngineV2Factory.soloPrefillStripeKey: "0"]).soloPrefillStripeTokens == nil)
    }

    @Test("the scheduler config carries exactly the resolved geometry")
    func schedulerConfigUsesGeometry() throws {
        let models: [any LanguageModel] = [
            try geometryGPTOSS(), try geometryGemma4Text(), try geometryDenseQwen(), try geometryMoEQwen(),
        ]
        for model in models {
            let resolved = geometry(model)
            let config = EngineV2Factory.productionSchedulerConfig(
                maxConcurrentRequests: 8, model: model, environment: [:])
            #expect(config.prefillChunkSize == resolved.prefillChunkTokens)
            #expect(config.maxBatchedTokensPerStep == resolved.maxBatchedTokensPerStep)
            #expect(config.soloPrefillStripeTokens == resolved.soloPrefillStripeTokens)
            #expect(config.bidirectionalMediaPrefillChunkCeiling
                == resolved.bidirectionalMediaPrefillChunkCeiling)
            #expect(config.maxConcurrentPartialPrefills == 1)
        }
    }

    @Test("pool sizing is unchanged: the largest schedulable chunk stays the old stripe")
    func pagedPoolChunkIsUnchanged() throws {
        // `makeSegmentedPagedBackend` sizes windowed rings, and the KV charges
        // derived from them, from max(chunk, stripe). The wide chunk, Gemma's
        // default and the measured opt-in elsewhere, replaces the 2,048-token
        // stripe rather than exceeding it, and media stays below it.
        let gemma = try geometryGemma4Text()
        #expect(geometry(gemma) == geometry(gemma, optIn))
        let models: [any LanguageModel] = [try geometryGPTOSS(), gemma, try geometryDenseQwen()]
        for model in models {
            let widened = geometry(model, optIn)
            let old = geometry(model, rollback)
            let ring = max(widened.prefillChunkTokens, widened.soloPrefillStripeTokens ?? 0)
            #expect(ring == max(old.prefillChunkTokens, old.soloPrefillStripeTokens ?? 0))
            #expect(widened.soloPrefillStripeTokens.map { $0 > widened.prefillChunkTokens } ?? true)
            #expect((widened.bidirectionalMediaPrefillChunkCeiling ?? 0) <= ring)
        }
    }

    @Test("512 and 2048 restore the SDK geometry, including the re-armed stripe")
    func explicitRollback() throws {
        #expect(geometry(try geometryGPTOSS(), rollback)
            == sdkGeometry(stripe: EngineV2Factory.defaultSoloPrefillStripeTokens))
        #expect(geometry(try geometryGemma4Text(), rollback)
            == sdkGeometry(stripe: EngineV2Factory.defaultSoloPrefillStripeTokens))
        #expect(geometry(try geometryDenseQwen(), rollback)
            == sdkGeometry(stripe: EngineV2Factory.defaultDenseQwenSoloPrefillStripeTokens))
        // The chunk alone already selects the SDK budget: twice 512 is below it.
        let gemma = try geometryGemma4Text()
        #expect(geometry(gemma, [EngineV2Factory.prefillChunkKey: "512"]) == geometry(gemma, rollback))
    }

    @Test("an explicit chunk applies to every family, scales the budget and keeps media narrow")
    func explicitChunkOverride() throws {
        #expect(geometry(try geometryMoEQwen(), [EngineV2Factory.prefillChunkKey: "2048"])
            == wide(stripe: nil))
        #expect(geometry(try geometryGPTOSS(), [EngineV2Factory.prefillChunkKey: "1024"])
            == Geometry(prefillChunkTokens: 1024, maxBatchedTokensPerStep: 2048,
                soloPrefillStripeTokens: EngineV2Factory.defaultSoloPrefillStripeTokens,
                bidirectionalMediaPrefillChunkCeiling: sdk.prefillChunkSize))
        #expect(geometry(try geometryDenseQwen(), [EngineV2Factory.prefillChunkKey: "8192"])
            == Geometry(prefillChunkTokens: 8192, maxBatchedTokensPerStep: 16384,
                soloPrefillStripeTokens: nil, bidirectionalMediaPrefillChunkCeiling: sdk.prefillChunkSize))
        #expect(geometry(nil, [EngineV2Factory.prefillChunkKey: "256"])
            == Geometry(prefillChunkTokens: 256, maxBatchedTokensPerStep: sdk.maxBatchedTokensPerStep,
                soloPrefillStripeTokens: EngineV2Factory.defaultSoloPrefillStripeTokens,
                bidirectionalMediaPrefillChunkCeiling: nil))
        let saturated = geometry(nil, [EngineV2Factory.prefillChunkKey: String(Int.max)])
        #expect(saturated.prefillChunkTokens == Int.max)
        #expect(saturated.maxBatchedTokensPerStep == Int.max)
    }

    @Test("a Gemma 4 chunk override never leaves the rings below a whole media block")
    func gemmaChunkOverrideCoversMediaBlock() throws {
        let gemma = try geometryGemma4Text()
        let block = EngineV2Factory.gemma4MaximumMediaBlockTokens
        func override(chunk: String, stripe: String) -> [String: String] {
            [EngineV2Factory.prefillChunkKey: chunk, EngineV2Factory.soloPrefillStripeKey: stripe]
        }
        let raised = Geometry(
            prefillChunkTokens: block, maxBatchedTokensPerStep: 2 * block,
            soloPrefillStripeTokens: nil, bidirectionalMediaPrefillChunkCeiling: sdk.prefillChunkSize)
        for (chunk, stripe) in [("256", "0"), ("512", "0"), (String(block - 1), "0"), ("256", "600")] {
            #expect(geometry(gemma, override(chunk: chunk, stripe: stripe)) == raised, "\(chunk), \(stripe)")
        }
        // A stripe above the block, or a chunk covering it, needs no change.
        #expect(geometry(gemma, override(chunk: "256", stripe: String(block + 1))).prefillChunkTokens == 256)
        #expect(geometry(gemma, override(chunk: String(block), stripe: "0")).prefillChunkTokens == block)
        // Families without bidirectional blocks keep the requested chunk.
        #expect(geometry(try geometryGPTOSS(), override(chunk: "256", stripe: "0")).prefillChunkTokens == 256)
    }

    @Test("a Gemma 4 step budget override never refuses a whole media block")
    func gemmaStepBudgetOverrideCoversMediaBlock() throws {
        // The stripe-sized ring holds the block, but submit validation also
        // bounds every block by the step budget (`CBv2MultimodalPlan.validate`).
        let block = EngineV2Factory.gemma4MaximumMediaBlockTokens
        let environment = [
            EngineV2Factory.prefillChunkKey: "256", EngineV2Factory.soloPrefillStripeKey: String(block),
            EngineV2Factory.stepTokenBudgetKey: "256",
        ]
        #expect(geometry(try geometryGemma4Text(), environment) == Geometry(
            prefillChunkTokens: 256, maxBatchedTokensPerStep: block,
            soloPrefillStripeTokens: block, bidirectionalMediaPrefillChunkCeiling: nil))
        #expect(geometry(try geometryGemma4Text(), [EngineV2Factory.stepTokenBudgetKey: "6144"])
            .maxBatchedTokensPerStep == 6144)
        // Families without bidirectional blocks keep the requested budget.
        #expect(geometry(try geometryGPTOSS(), environment).maxBatchedTokensPerStep == 256)
    }

    @Test("malformed or nonpositive chunks restore the SDK chunk for every family")
    func malformedChunkFailsTowardSDK() throws {
        let gemma = try geometryGemma4Text()
        for raw in ["0", "-512", "2k", "", " 2048"] {
            #expect(geometry(gemma, [EngineV2Factory.prefillChunkKey: raw])
                == sdkGeometry(stripe: EngineV2Factory.defaultSoloPrefillStripeTokens), "\(raw)")
        }
    }

    @Test("a step budget must cover the chunk; anything else restores the SDK budget")
    func stepBudgetOverride() throws {
        let gemma = try geometryGemma4Text()
        func budget(_ raw: String) -> Int {
            geometry(gemma, [EngineV2Factory.stepTokenBudgetKey: raw]).maxBatchedTokensPerStep
        }
        #expect(budget("6144") == 6144)
        #expect(budget("2048") == 2048)
        for raw in ["2047", "0", "-1", "4k", ""] {
            #expect(budget(raw) == sdk.maxBatchedTokensPerStep, "\(raw)")
        }
        let wideChunk = [
            EngineV2Factory.prefillChunkKey: "4096", EngineV2Factory.stepTokenBudgetKey: "1",
        ]
        #expect(geometry(nil, wideChunk).maxBatchedTokensPerStep == 4096)
    }

    @Test("Gemma 4 holds two decode-only steps after a chunk; 0 or any bad value rolls back")
    func gemmaDecodeStepsBetweenChunks() throws {
        let key = EngineV2Factory.gemma4DecodeStepsKey
        #expect(key == "DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        func steps(_ model: any LanguageModel, _ environment: [String: String] = [:]) -> Int {
            EngineV2Factory.productionSchedulerConfig(
                maxConcurrentRequests: 8, model: model, environment: environment
            ).decodeStepsBetweenPrefillChunks
        }
        let gemma = try geometryGemma4Text()
        #expect(steps(gemma) == 2)
        let cases = [
            ("0", 0), ("4", 4), (" 64 ", 64), ("", 2), (" ", 2), ("65", 0), ("-1", 0), ("off", 0), ("two", 0),
        ]
        for (raw, expected) in cases {
            #expect(steps(gemma, [key: raw]) == expected, "\(raw)")
        }
        // Chunk geometry is unchanged.
        #expect(geometry(gemma, [key: "4"]) == geometry(gemma))
        // Other families keep their own hold, whatever the key says: Qwen 3.5's
        // four steps, or none under its own rollback.
        for model in [try geometryDenseQwen(), try geometryMoEQwen()] as [any LanguageModel] {
            #expect(steps(model) == 4)
            #expect(steps(model, [key: "0"]) == 4)
            #expect(steps(model, [key: "9"]) == 4)
            #expect(steps(model, [key: "4", qwen35InterleaveKey: "0"]) == 0)
        }
    }

    @Test("GPT-OSS decode steps are opt-in; unset, 0 or any bad value keeps a chunk in every step")
    func gptossDecodeStepsBetweenChunks() throws {
        let key = EngineV2Factory.gptossDecodeStepsKey
        #expect(key == "DARKBLOOM_GPTOSS_DECODE_STEPS_BETWEEN_CHUNKS")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        func steps(_ model: any LanguageModel, _ environment: [String: String] = [:]) -> Int {
            EngineV2Factory.productionSchedulerConfig(
                maxConcurrentRequests: 8, model: model, environment: environment
            ).decodeStepsBetweenPrefillChunks
        }
        let gptoss = try geometryGPTOSS()
        #expect(steps(gptoss) == 0)
        let cases = [
            ("0", 0), ("1", 1), ("4", 4), (" 64 ", 64), ("", 0), (" ", 0), ("65", 0), ("-1", 0),
            ("off", 0), ("two", 0),
        ]
        for (raw, expected) in cases {
            #expect(steps(gptoss, [key: raw]) == expected, "\(raw)")
        }
        // Chunk geometry is unchanged, and Gemma 4's key does not move GPT-OSS.
        #expect(geometry(gptoss, [key: "4"]) == geometry(gptoss))
        #expect(steps(gptoss, [EngineV2Factory.gemma4DecodeStepsKey: "0"]) == 0)
        // Other families keep their own hold, whatever the key says: Qwen 3.5's
        // four steps, or none under its own rollback.
        for model in [try geometryDenseQwen(), try geometryMoEQwen()] as [any LanguageModel] {
            #expect(steps(model) == 4)
            #expect(steps(model, [key: "0"]) == 4)
            #expect(steps(model, [key: "9"]) == 4)
            #expect(steps(model, [key: "4", qwen35InterleaveKey: "0"]) == 0)
        }
    }
}

/// Drives production paged assemblies of tiny real models through the real
/// scheduler: a decoding row keeps the engine busy, so the measured prompt can
/// only prefill beside it.
@Suite("Production prefill geometry through the real scheduler", .serialized)
struct EngineV2PrefillGeometryEngineTests {
    private static let environment = [
        KVBackendGuardStore.pathEnvKey: "/dev/null",
        EngineV2KVQuantizationPolicy.environmentKey: "native",
        "DARKBLOOM_PREFIX_CACHE": "0",
    ]

    private func prefillBesideDecode(
        model: any LanguageModel, request: (CBv2RequestID) -> CBv2Request,
        overrides: [String: String] = [:], maxContextLength: Int
    ) async throws -> CBv2RequestTiming {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let build = try EngineV2Factory.makeProductionBuild(
            model: model, tokenizer: StubBridgeTokenizer(),
            kvBytesCapacity: 64 << 20, maxConcurrentRequests: 2, kvBackend: .paged,
            maxContextLength: maxContextLength,
            environment: Self.environment.merging(overrides) { _, explicit in explicit })
        #expect(build.kvBackendKind == .paged)
        let engine = build.engine
        do {
            let decoder = try engine.submit(CBv2Request(
                id: .init(1), promptTokens: Array(repeating: 3, count: 64),
                sampling: .init(temperature: 0), maxTokens: 512, prefixCacheEnabled: false))
            let firstToken = AsyncStream<Void>.makeStream()
            let drain = Task {
                var signalled = false
                for await event in decoder {
                    if case .delta = event, !signalled {
                        signalled = true
                        firstToken.continuation.yield()
                    }
                }
                firstToken.continuation.finish()
            }
            for await _ in firstToken.stream { break }
            let measured = try engine.submit(request(.init(2)))
            var timing: CBv2RequestTiming?
            for await event in measured {
                if case .finished(let reason, let usage) = event {
                    #expect(reason == .length)
                    timing = usage.timing
                }
            }
            engine.cancel(.init(1))
            await drain.value
            await engine.shutdown()
            return try #require(timing)
        } catch {
            await engine.shutdown()
            throw error
        }
    }

    @Test("a production build reports the geometry its engine was handed")
    func productionBuildReportsHandedGeometry() async throws {
        // Benchmark receipts record this. Policy that runs after
        // `prefillGeometry` (GLM's step limits, the calibrated Nemotron clamp)
        // is visible here and not in `prefillGeometry(model:environment:)`.
        let model = try geometryGPTOSS()
        func build(_ policy: ((inout CBv2SchedulerConfig) -> Void)?) throws -> EngineV2Factory.ProductionBuild {
            try EngineV2Factory.makeProductionBuild(
                model: model, tokenizer: StubBridgeTokenizer(), kvBytesCapacity: 64 << 20,
                maxConcurrentRequests: 2, kvBackend: .paged, maxContextLength: 2_048,
                environment: Self.environment, schedulerPolicy: policy)
        }
        let plain = try build(nil)
        await plain.engine.shutdown()
        #expect(plain.prefillGeometry == EngineV2Factory.prefillGeometry(model: model, environment: Self.environment))
        let narrowed = try build { scheduler in
            scheduler.prefillChunkSize = 256
            scheduler.maxBatchedTokensPerStep = 1_024
            scheduler.soloPrefillStripeTokens = nil
        }
        await narrowed.engine.shutdown()
        #expect(narrowed.prefillGeometry == Geometry(
            prefillChunkTokens: 256, maxBatchedTokensPerStep: 1_024, soloPrefillStripeTokens: nil,
            bidirectionalMediaPrefillChunkCeiling: nil))
    }

    @Test("a Gemma 4 production engine is handed its decode-only steps between chunks")
    func gemmaEngineReceivesDecodeSteps() async throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        func handed(_ overrides: [String: String]) async throws -> Int {
            let build = try EngineV2Factory.makeProductionBuild(
                model: try geometryGemma4Text(), tokenizer: StubBridgeTokenizer(),
                kvBytesCapacity: 64 << 20, maxConcurrentRequests: 2, kvBackend: .paged,
                maxContextLength: 2_048,
                environment: Self.environment.merging(overrides) { _, explicit in explicit })
            let steps = (build.engine as? EngineV2)?.schedulerConfig.decodeStepsBetweenPrefillChunks
            await build.engine.shutdown()
            return try #require(steps)
        }
        #expect(try await handed([:]) == EngineV2Factory.gemma4DefaultDecodeStepsBetweenChunks)
        #expect(try await handed([EngineV2Factory.gemma4DecodeStepsKey: "0"]) == 0)
        #expect(try await handed([EngineV2Factory.gemma4DecodeStepsKey: "4"]) == 4)
    }

    private static func textRequest(_ id: CBv2RequestID, tokens: Int) -> CBv2Request {
        CBv2Request(
            id: id, promptTokens: (0..<tokens).map { $0 % 100 + 1 },
            sampling: .init(temperature: 0), maxTokens: 2, prefixCacheEnabled: false)
    }

    @Test("a busy GPT-OSS engine keeps 512-token chunks; the opt-in prefills 2,048")
    func busyEngineChunkGeometry() async throws {
        let model = try geometryGPTOSS()
        let request = { (id: CBv2RequestID) in Self.textRequest(id, tokens: 5_000) }
        let widened = try await prefillBesideDecode(
            model: model, request: request, overrides: optIn, maxContextLength: 8_192)
        #expect(widened.prefillChunkTokensMax == 2_048)
        #expect(widened.prefillChunks == 3)
        #expect(widened.soloStripeChunks == 0)
        let sdk = try await prefillBesideDecode(model: model, request: request, maxContextLength: 8_192)
        #expect(sdk.prefillChunkTokensMax == 512)
        #expect(sdk.prefillChunks == UInt32((5_000 + 511) / 512))
        #expect(sdk.soloStripeChunks == 0)
    }

    @Test("Gemma 4 text widens beside decode while its bidirectional media keeps 512")
    func gemmaMediaKeepsSDKChunk() async throws {
        let hidden = 64
        let prompt = 1_800
        let text = try await prefillBesideDecode(
            model: try geometryGemma4Text(),
            request: { Self.textRequest($0, tokens: prompt) }, maxContextLength: 2_048)
        #expect(text.prefillChunkTokensMax == UInt32(prompt))
        #expect(text.prefillChunks == 1)

        let span = CBv2ImageSpan(tokenOffset: 1_100, length: 40)
        let embedding = MLXArray.zeros([1, span.length, hidden], dtype: .float32)
        eval(embedding)
        let media = try await prefillBesideDecode(
            model: try geometryGemma4Text(),
            request: { id in
                var request = Self.textRequest(id, tokens: prompt)
                request.multimodal = CBv2MultimodalInput(spans: [span]) { [embedding] }
                return request
            }, maxContextLength: 2_048)
        #expect(media.prefillChunkTokensMax == 512)
        #expect(media.prefillChunks == UInt32((prompt + 511) / 512))
        #expect(media.visionChunks == 1)
    }

    @Test("an undersized Gemma 4 chunk override still holds a whole media block")
    func gemmaUndersizedChunkHoldsMediaBlock() async throws {
        // Without a stripe a 256-token chunk would size the window rings at
        // 256 tokens, and the 300-token block chunk would trip the
        // `PagedSequenceKV` ring precondition.
        let span = CBv2ImageSpan(tokenOffset: 1_100, length: 300)
        let embedding = MLXArray.zeros([1, span.length, 64], dtype: .float32)
        eval(embedding)
        let media = try await prefillBesideDecode(
            model: try geometryGemma4Text(),
            request: { id in
                var request = Self.textRequest(id, tokens: 1_800)
                request.multimodal = CBv2MultimodalInput(spans: [span]) { [embedding] }
                return request
            },
            overrides: [EngineV2Factory.prefillChunkKey: "256", EngineV2Factory.soloPrefillStripeKey: "0"],
            maxContextLength: 2_048)
        #expect(media.visionChunks == 1)
        #expect(media.prefillChunkTokensMax == 512)
    }

    @Test("an undersized Gemma 4 step budget override still admits a whole media block")
    func gemmaUndersizedStepBudgetAdmitsMediaBlock() async throws {
        // A 256-token step budget would refuse the 300-token block at submit
        // (`spanTooLong`) even though the stripe-sized rings hold it.
        let span = CBv2ImageSpan(tokenOffset: 1_100, length: 300)
        let embedding = MLXArray.zeros([1, span.length, 64], dtype: .float32)
        eval(embedding)
        let media = try await prefillBesideDecode(
            model: try geometryGemma4Text(),
            request: { id in
                var request = Self.textRequest(id, tokens: 1_800)
                request.multimodal = CBv2MultimodalInput(spans: [span]) { [embedding] }
                return request
            },
            overrides: [
                EngineV2Factory.prefillChunkKey: "256",
                EngineV2Factory.soloPrefillStripeKey: String(EngineV2Factory.gemma4MaximumMediaBlockTokens),
                EngineV2Factory.stepTokenBudgetKey: "256",
            ],
            maxContextLength: 2_048)
        #expect(media.visionChunks == 1)
        #expect(media.prefillChunkTokensMax >= UInt32(span.length))
    }

    @Test("Qwen4-35B-A3B uses its release stripe for both the grid and step budget")
    func qwen4MoEWidensStripeAndStepBudget() throws {
        let stripe = 4096
        #expect(EngineV2Factory.defaultSoloPrefillStripeTokens == 2048)

        for (label, model) in Qwen4DecodeStepsDefaultTests.loadedTargets(
            textType: "qwen4_moe_text", topLevelType: "qwen4_moe")
        {
            let defaultGeometry = geometry(model)
            #expect(defaultGeometry == Geometry(
                prefillChunkTokens: 512, maxBatchedTokensPerStep: stripe,
                soloPrefillStripeTokens: stripe, bidirectionalMediaPrefillChunkCeiling: nil), "\(label)")

            // The 2,048 grid comes only from the M5 Ultra shipping profile, applied at
            // process start; without it M5 Ultra and M5 Max take the 4,096 default.
            let profile = SDKFeatureDefaults.plan(
                onByDefault: [], shippingProfile: SDKFeatureDefaults.shippingProfiles["applegpu_g17d"] ?? [:],
                environment: [:]).set
            #expect(profile[EngineV2Factory.qwen4A3BStripeKey] == "2048")
            for chip in [(family: ChipFamily.m5, tier: ChipTier.ultra), (family: ChipFamily.m5, tier: ChipTier.max)] {
                let bare = EngineV2Factory.prefillGeometry(model: model, chipIdentity: chip, environment: [:])
                #expect(bare.soloPrefillStripeTokens == stripe, "\(label) \(chip)")
                #expect(bare.maxBatchedTokensPerStep == stripe, "\(label) \(chip)")
                let shipped = EngineV2Factory.prefillGeometry(model: model, chipIdentity: chip, environment: profile)
                #expect(shipped.soloPrefillStripeTokens == 2048, "\(label) \(chip)")
                #expect(shipped.maxBatchedTokensPerStep == 6208, "\(label) \(chip)")
            }

            let key = EngineV2Factory.qwen4A3BStripeKey
            for width in [2048, 4096, 8192] {
                let shell = [key: String(width)]
                let service = LaunchAgent.passthroughEnvironment(from: shell)
                #expect(geometry(model, shell) == geometry(model, service))
                #expect(geometry(model, service).soloPrefillStripeTokens == width)
                #expect(geometry(model, service).maxBatchedTokensPerStep == width)
            }
            let equal = [key: "2048", EngineV2Factory.prefillChunkKey: "2048"]
            let saved = LaunchAgent.passthroughEnvironment(from: equal)
            #expect(geometry(model, saved) == geometry(model, equal))
            #expect(geometry(model, saved).soloPrefillStripeTokens == nil)
            #expect(geometry(model, saved).prefillChunkTokens == 2048)
            #expect(geometry(model, [key: "0"]).soloPrefillStripeTokens == nil)
            #expect(geometry(model, [key: "513"]) == defaultGeometry)

            let wide8k = geometry(model, [EngineV2Factory.soloPrefillStripeKey: "8192"])
            #expect(wide8k == Geometry(
                prefillChunkTokens: 512, maxBatchedTokensPerStep: 8192,
                soloPrefillStripeTokens: 8192, bidirectionalMediaPrefillChunkCeiling: nil), "\(label)")

            let narrow2k = geometry(model, [EngineV2Factory.soloPrefillStripeKey: "2048"])
            #expect(narrow2k == Geometry(
                prefillChunkTokens: 512, maxBatchedTokensPerStep: 2048,
                soloPrefillStripeTokens: 2048, bidirectionalMediaPrefillChunkCeiling: nil), "\(label)")

            let stripeOff = geometry(model, [EngineV2Factory.soloPrefillStripeKey: "0"])
            #expect(stripeOff == Geometry(
                prefillChunkTokens: 512, maxBatchedTokensPerStep: 2048,
                soloPrefillStripeTokens: nil, bidirectionalMediaPrefillChunkCeiling: nil), "\(label)")

            // Step budget never clamps below the stripe, and honors an explicit larger budget.
            #expect(geometry(model, [
                EngineV2Factory.soloPrefillStripeKey: "8192",
                EngineV2Factory.stepTokenBudgetKey: "2048",
            ]).maxBatchedTokensPerStep == 8192, "\(label)")
            #expect(geometry(model, [
                EngineV2Factory.stepTokenBudgetKey: "10240",
            ]).maxBatchedTokensPerStep == 10240, "\(label)")
        }

        // Flash-Next (`qwen4_exp`) retains the global 2,048-token default stripe and step budget.
        for (label, model) in Qwen4DecodeStepsDefaultTests.loadedTargets(
            textType: "qwen4_exp_text", topLevelType: "qwen4_exp")
        {
            #expect(geometry(model, [EngineV2Factory.qwen4A3BStripeKey: "8192"]) == geometry(model))
            #expect(geometry(model) == sdkGeometry(stripe: EngineV2Factory.defaultSoloPrefillStripeTokens),
                "\(label)")
        }

        // The paged pool follows both the release stripe and an explicit wider stripe.
        for (overrides, expected) in [([String: String](), stripe), ([EngineV2Factory.soloPrefillStripeKey: "8192"], 8192)] {
            let qwen4Text = Qwen4ExpTextModel(Qwen4DecodeStepsDefaultTests.tinyText(modelType: "qwen4_moe_text"))
            eval(qwen4Text)
            let prepared = try EngineV2Factory.prepareProductionBackend(
                model: qwen4Text, kvBytesCapacity: 128 << 20, maxConcurrentRequests: 2,
                kvBackend: .paged, maxContextLength: 8192,
                environment: Self.environment.merging(overrides) { _, explicit in explicit })
            #expect(prepared.kind == .paged)
            #expect(prepared.schedulerConfig.soloPrefillStripeTokens == expected)
            #expect(prepared.schedulerConfig.maxBatchedTokensPerStep == expected)
            #expect(prepared.pagedPoolConfig?.maxPrefillChunk == expected)
        }
    }
}
