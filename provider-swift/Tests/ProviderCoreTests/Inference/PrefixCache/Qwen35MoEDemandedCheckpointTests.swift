// Copyright © 2026 Eigen Labs.

import CryptoKit
import Foundation
import MLX
import MLXLLM
@testable import MLXLMCommon
import Testing

@_spi(Benchmarking) @testable import ProviderCore

/// Pure-CPU fixture constructing tiny `Qwen35MoEModel` / `Qwen35Model`
/// instances on `Device.cpu` plus real empty `SSDHybridCheckpointStore`s.
/// Zero Metal/GPU execution and zero model weight loads.
private final class Qwen35MoEDemandedCheckpointFixture {
    let root: URL
    private var stores: [SSDHybridCheckpointStore] = []

    init() {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("qwen35-moe-demanded-\(UUID().uuidString)")
    }

    func makeConfiguration(moe: Bool, fullAttentionInterval: Int = 2) throws -> Qwen35Configuration {
        let json = """
            {
                "model_type": "\(moe ? "qwen3_5_moe" : "qwen3_5")",
                "text_config": {
                    "model_type": "\(moe ? "qwen3_5_moe_text" : "qwen3_5_text")",
                    "hidden_size": 64,
                    "num_hidden_layers": 2,
                    "intermediate_size": 64,
                    "num_attention_heads": 2,
                    "num_key_value_heads": 1,
                    "head_dim": 32,
                    "linear_num_value_heads": 1,
                    "linear_num_key_heads": 1,
                    "linear_key_head_dim": 32,
                    "linear_value_head_dim": 32,
                    "linear_conv_kernel_dim": 4,
                    "full_attention_interval": \(fullAttentionInterval),
                    "vocab_size": 64,
                    "num_experts": \(moe ? 4 : 0),
                    "num_experts_per_tok": \(moe ? 2 : 0),
                    "moe_intermediate_size": 32,
                    "shared_expert_intermediate_size": 32,
                    "norm_topk_prob": true
                }
            }
            """
        return try JSONDecoder().decode(Qwen35Configuration.self, from: Data(json.utf8))
    }

    func makeMoE(fullAttentionInterval: Int = 2) throws -> Qwen35MoEModel {
        let config = try makeConfiguration(moe: true, fullAttentionInterval: fullAttentionInterval)
        return Device.withDefaultDevice(.cpu) { Qwen35MoEModel(config) }
    }

    func makeDense(fullAttentionInterval: Int = 2) throws -> Qwen35Model {
        let config = try makeConfiguration(moe: false, fullAttentionInterval: fullAttentionInterval)
        return Device.withDefaultDevice(.cpu) { Qwen35Model(config) }
    }

    func store(
        modelID: String = SDKFeatureDefaults.qwen36CatalogModelID,
        floor: Int = 1_024,
        layout: String = CBv2CompleteCheckpointManifest.pagedLayout
    ) throws -> SSDHybridCheckpointStore {
        let modelRoot = root.appendingPathComponent(String(format: "%012x", stores.count))
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)
        let identity = CBv2CompleteCheckpointIdentity(
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractID: String(repeating: "b", count: 64),
            buildID: "fixture-build",
            numericsFingerprint: "fixture-numerics")
        let store = SSDHybridCheckpointStore(
            config: .init(
                modelId: modelID, identity: identity, backendLayout: layout,
                root: modelRoot, dedicatedRoot: root, epochStore: nil,
                maxReadBytes: 16 << 20, maxStageMillis: 1_000, minEffectiveTokens: floor,
                ttlSeconds: 1_800, strictFsync: false, nowSeconds: { 100 },
                diskBudgetBytes: { 1 << 30 }, maintainWholeRoot: {}),
            kekKey: SymmetricKey(data: Data(repeating: 9, count: 32)),
            kvBudget: nil, diskBudget: SSDDiskBudget(), maxWriteBytesPerDay: 1 << 30)
        stores.append(store)
        return store
    }

    func remove() {
        stores.forEach { $0.close() }
        try? FileManager.default.removeItem(at: root)
    }
}

@Suite("Qwen35MoEModel demanded short and latest checkpoints", .serialized)
struct Qwen35MoEDemandedCheckpointTests {
    static let shortKey = EngineV2Factory.qwen35MoEDemandedShortCheckpointKey
    static let latestKey = EngineV2Factory.qwen35MoEDemandedLatestCheckpointKey

    @Test("both gates default OFF for Qwen35MoEModel while dense Qwen35Model stays enabled")
    func defaultOffForMoEAndDenseUnchanged() throws {
        let fixture = Qwen35MoEDemandedCheckpointFixture()
        defer { fixture.remove() }
        let moe = try fixture.makeMoE()
        let dense = try fixture.makeDense()
        let store = try fixture.store()
        #expect(!moe.cbv2RecurrentStateSpec.layers.isEmpty)

        for value in [nil, "", "0", "false", "no", "off", " OFF ", "2", "junk"] as [String?] {
            let env: [String: String] = value.map { [Self.shortKey: $0, Self.latestKey: $0] } ?? [:]
            #expect(
                EngineV2Factory.demandedShortCheckpointMinimumTokens(
                    model: moe, backend: .paged, store: store, environment: env) == nil,
                "short off for \(String(describing: value))")
            #expect(
                EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                    model: moe, backend: .paged, store: store, environment: env) == nil,
                "latest off for \(String(describing: value))")
        }

        // Dense Qwen stays enabled regardless of the Qwen 3.6 MoE opt-ins.
        #expect(
            EngineV2Factory.demandedShortCheckpointMinimumTokens(
                model: dense, backend: .paged, store: store, environment: [:]) == 1_024)
        #expect(
            EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                model: dense, backend: .paged, store: store, environment: [:]) == 1_024)

        // Benchmark SPI still works for Qwen35MoEModel when the serving opt-in is unset.
        #expect(
            EngineV2Factory.demandedShortCheckpointMinimumTokens(
                model: moe, backend: .paged, store: store,
                constructionPurpose: .benchmark,
                checkpointPartition: .demandedRecurrentQualification,
                environment: [:]) == 1_024)
    }

    @Test("opt-in gates independently enable demanded short and latest checkpoints across supported floors and layouts")
    func optInEnablesShortAndLatestIndependently() throws {
        let fixture = Qwen35MoEDemandedCheckpointFixture()
        defer { fixture.remove() }
        let moe = try fixture.makeMoE()

        for word in ["1", "true", "YES", " on ", "TrUe"] {
            for floor in [1_024, 1_536, 2_048] {
                for layout in [
                    CBv2CompleteCheckpointManifest.pagedLayout,
                    CBv2CompleteCheckpointManifest.nativeQuantizedPagedLayout,
                ] {
                    let store = try fixture.store(floor: floor, layout: layout)

                    // Short opt-in alone does not activate latest.
                    #expect(
                        EngineV2Factory.demandedShortCheckpointMinimumTokens(
                            model: moe, backend: .paged, store: store,
                            environment: [Self.shortKey: word]) == floor)
                    #expect(
                        EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                            model: moe, backend: .paged, store: store,
                            environment: [Self.shortKey: word]) == nil)

                    // Latest opt-in alone does not activate short.
                    #expect(
                        EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                            model: moe, backend: .paged, store: store,
                            environment: [Self.latestKey: word]) == floor)
                    #expect(
                        EngineV2Factory.demandedShortCheckpointMinimumTokens(
                            model: moe, backend: .paged, store: store,
                            environment: [Self.latestKey: word]) == nil)
                }
            }
        }
    }

    @Test("safety bounds enforce paged store, layout, >=1024 aligned floor, and non-empty recurrent state")
    func safetyBoundsAreMandatory() throws {
        let fixture = Qwen35MoEDemandedCheckpointFixture()
        defer { fixture.remove() }
        let moe = try fixture.makeMoE()
        let bothOn = [Self.shortKey: "1", Self.latestKey: "1"]

        // Absent store or non-paged backend is refused.
        #expect(
            EngineV2Factory.demandedShortCheckpointMinimumTokens(
                model: moe, backend: .paged, store: nil, environment: bothOn) == nil)
        #expect(
            EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                model: moe, backend: .paged, store: nil, environment: bothOn) == nil)
        let validStore = try fixture.store()
        #expect(
            EngineV2Factory.demandedShortCheckpointMinimumTokens(
                model: moe, backend: .contiguous, store: validStore, environment: bothOn) == nil)
        #expect(
            EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                model: moe, backend: .contiguous, store: validStore, environment: bothOn) == nil)

        // Floors below 1,024 or not aligned to PrefixCachePolicy.blockSize (256) are refused.
        for badFloor in [0, 256, 512, 768, 1_023, 1_025, 1_100, 1_500] {
            let store = try fixture.store(floor: badFloor)
            #expect(
                EngineV2Factory.demandedShortCheckpointMinimumTokens(
                    model: moe, backend: .paged, store: store, environment: bothOn) == nil,
                "short rejects floor \(badFloor)")
            #expect(
                EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                    model: moe, backend: .paged, store: store, environment: bothOn) == nil,
                "latest rejects floor \(badFloor)")
        }

        // Unsupported layouts are refused.
        for badLayout in [
            CBv2CompleteCheckpointManifest.layout,
            CBv2CompleteCheckpointManifest.historicalAttentionLayout,
            CBv2CompleteCheckpointManifest.pagedAsymmetricMTPLayout,
            CBv2CompleteCheckpointManifest.quantizedPagedLayout,
        ] {
            let store = try fixture.store(layout: badLayout)
            #expect(
                EngineV2Factory.demandedShortCheckpointMinimumTokens(
                    model: moe, backend: .paged, store: store, environment: bothOn) == nil,
                "short rejects layout \(badLayout)")
            #expect(
                EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                    model: moe, backend: .paged, store: store, environment: bothOn) == nil,
                "latest rejects layout \(badLayout)")
        }

        // Attention-only Qwen35MoEModel (no recurrent GDN layers) is refused.
        let attentionOnly = try fixture.makeMoE(fullAttentionInterval: 1)
        #expect(attentionOnly.cbv2RecurrentStateSpec.layers.isEmpty)
        #expect(
            EngineV2Factory.demandedShortCheckpointMinimumTokens(
                model: attentionOnly, backend: .paged, store: validStore, environment: bothOn) == nil)
        #expect(
            EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                model: attentionOnly, backend: .paged, store: validStore, environment: bothOn) == nil)

        // Plain Qwen35TextModel does not inherit Qwen35MoEModel opt-in.
        let textConfig = try fixture.makeConfiguration(moe: true).textConfig
        let plainText = Device.withDefaultDevice(.cpu) { Qwen35TextModel(textConfig) }
        #expect(
            EngineV2Factory.demandedShortCheckpointMinimumTokens(
                model: plainText, backend: .paged, store: validStore, environment: bothOn) == nil)
        #expect(
            EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                model: plainText, backend: .paged, store: validStore, environment: bothOn) == nil)
    }

    @Test("SDK demandedCheckpointRange captures solo 1,025-2,048 prompts and bounds tail loss on Qwen35MoEModel stripe")
    func schedulerDemandedRangeGeometryOnMoEStripe() throws {
        let fixture = Qwen35MoEDemandedCheckpointFixture()
        defer { fixture.remove() }
        let moe = try fixture.makeMoE()
        let store = try fixture.store(floor: 1_024)
        let stripe = EngineV2Factory.defaultSoloPrefillStripeTokens
        #expect(stripe == 2_048)
        #expect(CBv2SchedulerConfig.demandedBoundaryAlignment == PrefixCachePolicy.blockSize)

        // Baseline (opt-ins off): solo 1,500-token prompt runs as one terminal range (0 captures),
        // and 4,000-token prompt's tail 2,048..<4,000 runs as one terminal range (1,952 tokens lost).
        var offConfig = CBv2SchedulerConfig(enablePrefixCache: true)
        offConfig.demandedShortCheckpointMinimumTokens = EngineV2Factory.demandedShortCheckpointMinimumTokens(
            model: moe, backend: .paged, store: store, environment: [:])
        offConfig.demandedLatestCheckpointMinimumTokens = EngineV2Factory.demandedLatestCheckpointMinimumTokens(
            model: moe, backend: .paged, store: store, environment: [:])
        #expect(
            offConfig.demandedCheckpointRange(
                promptTokens: 1_500, hintTokens: 1_500, computedTokens: 0, proposed: 1_500,
                armedSoloStripeTokens: stripe, hasPrefixReuse: false,
                requestAllowsCheckpoint: true, continuation: nil).count == 1_500)
        #expect(
            offConfig.demandedCheckpointRange(
                promptTokens: 4_000, hintTokens: nil, computedTokens: 2_048, proposed: 1_952,
                armedSoloStripeTokens: stripe, hasPrefixReuse: false,
                requestAllowsCheckpoint: true, continuation: nil).count == 1_952)

        // Short opt-in ON: solo 1,500-token prompt with repeat hint splits at 1,280 (256-aligned interior).
        var shortConfig = CBv2SchedulerConfig(enablePrefixCache: true)
        shortConfig.demandedShortCheckpointMinimumTokens = EngineV2Factory.demandedShortCheckpointMinimumTokens(
            model: moe, backend: .paged, store: store, environment: [Self.shortKey: "1"])
        let shortRange = shortConfig.demandedCheckpointRange(
            promptTokens: 1_500, hintTokens: 1_500, computedTokens: 0, proposed: 1_500,
            armedSoloStripeTokens: stripe, hasPrefixReuse: false,
            requestAllowsCheckpoint: true, continuation: nil)
        #expect(shortRange.count == 1_280)
        #expect(shortRange.count.isMultiple(of: PrefixCachePolicy.blockSize))
        // Novel prompt (hint below floor) keeps ordinary single-range geometry.
        #expect(
            shortConfig.demandedCheckpointRange(
                promptTokens: 1_500, hintTokens: 256, computedTokens: 0, proposed: 1_500,
                armedSoloStripeTokens: stripe, hasPrefixReuse: false,
                requestAllowsCheckpoint: true, continuation: nil).count == 1_500)

        // Latest opt-in ON: solo 1,500-token prompt (even without hint) captures at 1,280 (>=64 token margin),
        // and 4,000-token prompt's tail captures at 3,840 (saving 1,792 tokens; only 160 tail tokens left).
        var latestConfig = CBv2SchedulerConfig(enablePrefixCache: true)
        latestConfig.demandedLatestCheckpointMinimumTokens = EngineV2Factory.demandedLatestCheckpointMinimumTokens(
            model: moe, backend: .paged, store: store, environment: [Self.latestKey: "1"])
        let shortLatest = latestConfig.demandedCheckpointRange(
            promptTokens: 1_500, hintTokens: nil, computedTokens: 0, proposed: 1_500,
            armedSoloStripeTokens: stripe, hasPrefixReuse: false,
            requestAllowsCheckpoint: true, continuation: nil)
        #expect(shortLatest.count == 1_280)
        #expect(1_500 - shortLatest.count >= CBv2SchedulerConfig.demandedLatestPromptEndMarginTokens)

        let tailLatest = latestConfig.demandedCheckpointRange(
            promptTokens: 4_000, hintTokens: nil, computedTokens: 2_048, proposed: 1_952,
            armedSoloStripeTokens: stripe, hasPrefixReuse: false,
            requestAllowsCheckpoint: true, continuation: nil)
        #expect(2_048 + tailLatest.count == 3_840)
        #expect(tailLatest.count == 1_792)
        #expect((2_048 + tailLatest.count).isMultiple(of: PrefixCachePolicy.blockSize))

        // Tail shorter than the 1,024-token floor past computedTokens (2,900 -> latest 2,816, gain 768 < 1,024)
        // stays one ordinary range.
        #expect(
            latestConfig.demandedCheckpointRange(
                promptTokens: 2_900, hintTokens: nil, computedTokens: 2_048, proposed: 852,
                armedSoloStripeTokens: stripe, hasPrefixReuse: false,
                requestAllowsCheckpoint: true, continuation: nil).count == 852)
    }

    @Test("LaunchAgent forwards both demanded-checkpoint opt-in keys and production wiring passes environment")
    func passthroughAndProductionWiring() throws {
        for key in [Self.shortKey, Self.latestKey] {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(!WatchdogAgent.passthroughEnvKeys.contains(key), "\(key)")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
            #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
        }

        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // PrefixCache
            .deletingLastPathComponent()  // Inference
            .deletingLastPathComponent()  // ProviderCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // provider-swift
            .appendingPathComponent("Sources/ProviderCore/Inference/Engine/Factory")
        let productionSource = try String(
            contentsOf: sources.appendingPathComponent("EngineV2Factory+Production.swift"),
            encoding: .utf8
        ).filter { !$0.isWhitespace }
        #expect(productionSource.contains("demandedShortCheckpointMinimumTokens(model:model,backend:preparedBackend.kind,store:completePrefixCache,constructionPurpose:constructionPurpose,checkpointPartition:checkpointPartition,environment:environment)"))
        #expect(productionSource.contains("demandedLatestCheckpointMinimumTokens(model:model,backend:preparedBackend.kind,store:completePrefixCache,environment:environment)"))

        let slotSource = try String(
            contentsOf: sources.appendingPathComponent("EngineV2SlotFactory.swift"),
            encoding: .utf8
        ).filter { !$0.isWhitespace }
        #expect(
            slotSource.contains(
                "layerSubmissionStride:layerSubmission.stride,"
                    + "neighborRules:EngineNeighborRules.rules(modelID:modelId,environment:environment),"
                    + "mixedCarryRounds:MTPAutomaticVerificationPolicy.mixedCarryRounds(modelID:modelId),"
                    + "environment:environment)"))
    }
}
