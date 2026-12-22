import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Testing

@testable import ProviderCore

// This tiny eligibility fixture has no PLE layers and is not a full-artifact
// SSD/prefix restore qualification. Those require separate same-tuple evidence.
@Suite("Qwen4 native paging and complete prefix eligibility", .serialized)
struct Qwen4PagingPrefixIntegrationTests {
    private let flashNextID = "DarkBloom/Qwen3.8-Flash-Next-Q4-mtp"

    private var environment: [String: String] {
        [KVBackendGuardStore.pathEnvKey: "/dev/null",
         EngineV2KVQuantizationPolicy.environmentKey: "native"]
    }

    private func tinyTarget(modelType: String = "qwen4_exp_text") throws -> Qwen4ExpTextModel {
        var text = Qwen4ExpTextConfiguration()
        text.modelType = modelType
        text.hiddenSize = 64
        text.hiddenLayers = 2
        text.attentionHeads = 2
        text.kvHeads = 1
        text.headDim = 64
        text.linearNumValueHeads = 2
        text.linearNumKeyHeads = 1
        text.linearKeyHeadDim = 64
        text.linearValueHeadDim = 64
        text.vocabularySize = 64
        text.maxPositionEmbeddings = 512
        text.fullAttentionInterval = 2
        text.layerTypes = ["linear_attention", "qwen_sparse_attention"]
        text.hcCount = 2
        text.hcLowrank = 8
        text.pleLayerIds = []
        text.pleEmbedDim = 64
        text.indexerNHeads = 2
        text.indexerKVHeads = 1
        text.indexerHeadDim = 32
        text.indexerBudget = 16
        text.indexerCompressRatio = 4
        text.numExperts = 1
        text.numExpertsPerTok = 1
        text.sharedExpertIntermediateSize = 32
        text.moeIntermediateSize = 32
        text.mropeSection = [2, 1, 1]
        // Evaluate the random weights, as a loaded model's are. The compiled
        // hyper-connection trace captures the weights; unevaluated, MLX's
        // recursive compile walks their graph into the process-global random
        // key chain, which every earlier unevaluated draw in the test process
        // lengthens, and overflows the test thread's stack (SIGBUS).
        let model = Qwen4ExpTextModel(text)
        eval(model)
        return model
    }

    private func preparation(
        _ model: Qwen4ExpTextModel,
        selection: EngineV2KVBackendSelection = .auto,
        paged: Bool = true,
        precision: EngineV2KVQuantizationSelection = .native
    ) throws -> EngineV2Factory.ProductionBackendPreparation {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        var environment = environment
        environment[EngineV2KVQuantizationPolicy.environmentKey] = precision.rawValue
        if !paged {
            environment[EngineV2KVBackendPolicy.killSwitchEnvKey] = "0"
        }
        return try EngineV2Factory.prepareProductionBackend(
            model: model, modelID: flashNextID,
            kvBytesCapacity: 128 << 20, maxConcurrentRequests: 1,
            kvBackend: selection, maxContextLength: 1024,
            environment: environment)
    }

    @Test("Balanced Flash-Next keeps indexer/recurrent state and uses packed complete attention")
    func balancedTargetUsesPackedCompleteFormat() throws {
        let model = try tinyTarget()
        let prepared = try preparation(model, precision: .balanced)
        #expect(prepared.kind == .paged && prepared.kvQuantization == .balanced)
        #expect(prepared.fallbackReason == nil)
        let format = try #require(prepared.pagedPoolConfig?.quantization)
        #expect(format.keyBits == 4 && format.valueBits == 4)
        #expect(prepared.layerKinds.count == 1)
        #expect(prepared.layerKinds[0].qwen4IndexerCompressRatio == 4)
        #expect(model.cbv2RecurrentStateSpec.layers.count == 1)
        #expect(!prepared.residentPrefixCacheEnabled)
        let identity = try #require(storage(prepared))
        #expect(identity.backendLayout == CBv2CompleteCheckpointManifest.quantizedPagedLayout)
        #expect(identity.fingerprintFields["storage.quantization"] == format.identity)
    }

    private func storage(
        _ prepared: EngineV2Factory.ProductionBackendPreparation
    ) -> CompleteCheckpointStorageIdentity? {
        EngineV2SlotFactory.completeCheckpointStorage(
            kind: prepared.kind, layerKinds: prepared.layerKinds,
            supportsRecurrent: prepared.modelCapabilities.supportsRecurrentCheckpointReuse,
            supportsHistoricalAttention: false,
            modelDTypes: prepared.nativeLayerDTypes,
            nativeDTypes: prepared.nativeLayerDTypes, pagedConfig: prepared.pagedPoolConfig,
            assistant: .persistentCodec)
    }

    @Test("Automatic Flash-Next backend uses native pages and complete recurrent checkpoints")
    func automaticNativeTarget() throws {
        let model = try tinyTarget()
        let prepared = try preparation(model)
        #expect(prepared.kind == .paged)
        #expect(prepared.fallbackReason == nil)
        #expect(prepared.pagedPoolConfig?.segmentSizeBytes != nil)
        #expect(prepared.pagedPoolConfig?.pageSize == CBv2PagedDefaults.pageSize)
        #expect(prepared.layerKinds.count == 1)
        #expect(prepared.layerKinds[0].qwen4IndexerCompressRatio == 4)
        #expect(model.cbv2RecurrentStateSpec.layers.count == 1)
        #expect(!prepared.modelCapabilities.supportsPrefixReuse)
        #expect(prepared.modelCapabilities.supportsRecurrentCheckpointReuse)
        #expect(prepared.modelCapabilities.requiresNativePagedKV)
        #expect(!prepared.residentPrefixCacheEnabled)
        #expect(storage(prepared)?.backendLayout == CBv2CompleteCheckpointManifest.pagedLayout)
        #expect(!EngineV2KVBackendPolicy.degradesPagedFailure(selection: .paged))
    }

    @Test("Kill switch can force contiguous; explicit paged construction stays paged")
    func killSwitchVersusExplicitPaged() throws {
        let model = try tinyTarget()
        let automatic = try preparation(model, selection: .auto, paged: false)
        #expect(automatic.kind == .contiguous)
        #expect(automatic.fallbackReason == "kill_switch")
        let explicit = try preparation(model, selection: .paged, paged: true)
        #expect(explicit.kind == .paged)
        #expect(explicit.fallbackReason == nil)
        #expect(storage(explicit)?.backendLayout == CBv2CompleteCheckpointManifest.pagedLayout)
    }

    @Test("Complete prefix stays off for baselines and constructs only when enabled")
    func completePrefixBaselineOff() {
        #expect(!PrefixCachePolicy.isEnabled(
            modelId: flashNextID,
            environment: [PrefixCachePolicy.environmentFlag: "0"]))
        #expect(PrefixCachePolicy.isEnabled(modelId: flashNextID, environment: [:]))
        #expect(PrefixCachePolicy.residentConfig(
            modelId: flashNextID, promptContractID: "contract", environment: [:]) == nil)
        #expect(PrefixCachePolicy.hybridConfig(
            modelId: flashNextID, promptContractID: "contract", kvBytesCapacity: 128 << 20,
            hasMTPDrafter: true, supportsMTPPrefixCheckpoint: true,
            environment: [PrefixCachePolicy.environmentFlag: "0",
                          PrefixCachePolicy.memoryEnvironmentFlag: "1"]) == nil)
    }

    @Test("near-prompt-end demanded cut stays off for Qwen4 MoE until its switch is on")
    func nearEndDemandedCutIsGatedForQwen4MoE() async throws {
        let moe = try tinyTarget(modelType: "qwen4_moe_text")
        let flash = try tinyTarget()
        let fixture = try SSDHybridCheckpointTestFixture(paged: true)
        defer { fixture.remove() }
        let store = try fixture.makeStore()
        defer { store.close() }
        let key = EngineV2Factory.qwen4NearEndCheckpointKey
        let on = [key: "1"]
        #expect(EngineV2Factory.demandedLatestCheckpointMinimumTokens(
            model: moe, backend: .paged, store: store, environment: [:]) == nil)
        for off in ["", "0", "off", "false", "no", "2"] {
            #expect(EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                model: moe, backend: .paged, store: store, environment: [key: off]) == nil)
        }
        for word in ["1", " TRUE ", "yes", "on"] {
            #expect(EngineV2Factory.demandedLatestCheckpointMinimumTokens(
                model: moe, backend: .paged, store: store, environment: [key: word])
                == store.config.minEffectiveTokens)
        }
        #expect(EngineV2Factory.demandedLatestCheckpointMinimumTokens(
            model: flash, backend: .paged, store: store, environment: on) == nil)
        #expect(EngineV2Factory.demandedLatestCheckpointMinimumTokens(
            model: moe, backend: .contiguous, store: store, environment: on) == nil)
        #expect(EngineV2Factory.demandedLatestCheckpointMinimumTokens(
            model: moe, backend: .paged, store: nil, environment: on) == nil)
        #expect(EngineV2Factory.demandedShortCheckpointMinimumTokens(
            model: moe, backend: .paged, store: store) == nil)
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [])[key] == "1")
        #expect(!SDKFeatureDefaults.onByDefault.contains(key))
        await store.closeAndWait()
    }
}
