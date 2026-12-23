import Foundation
import MLX
import MLXLMCommon
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

@Suite("Complete checkpoint identity")
struct PrefixCacheCheckpointIdentityTests {
    @Test("Normalization v10 and renderer v4 separate prior memory and disk cache identities")
    func normalizationVersionFence() throws {
        struct Vector: Decodable {
            let artifacts: [ManifestFile]
            let expected_prompt_contract_id: String
            let legacy_v6_prompt_contract_id: String
            let legacy_v7_prompt_contract_id: String
            let legacy_v8_prompt_contract_id: String
            let legacy_v9_prompt_contract_id: String
        }
        struct Corpus: Decodable { let vectors: [Vector] }
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf:
            root.appendingPathComponent("fixtures/prompt-contract/v1/contract_vectors.json")))
        #expect(!corpus.vectors.isEmpty)
        for vector in corpus.vectors {
            let current = try PromptContractIdentity.compute(files: vector.artifacts)
            #expect(current == vector.expected_prompt_contract_id)
            for old in [vector.legacy_v6_prompt_contract_id, vector.legacy_v7_prompt_contract_id,
                vector.legacy_v8_prompt_contract_id, vector.legacy_v9_prompt_contract_id] {
                #expect(current != old)
                let oldIdentity = try #require(identity(prompt: old))
                let newIdentity = try #require(identity(prompt: current))
                #expect(oldIdentity.modelAggregateHash == newIdentity.modelAggregateHash)
                #expect(oldIdentity.buildID == newIdentity.buildID)
                #expect(oldIdentity.numericsFingerprint == newIdentity.numericsFingerprint)
                #expect(oldIdentity != newIdentity)
                let layout = CBv2CompleteCheckpointManifest.historicalAttentionLayout
                #expect(SSDHybridCheckpointStoreFactory.namespace(modelId: "same-model", identity: oldIdentity, backendLayout: layout)
                    != SSDHybridCheckpointStoreFactory.namespace(modelId: "same-model", identity: newIdentity, backendLayout: layout))
                let tokens = Array(0..<257)
                let oldHasher = CBv2BlockHasher(promptContractID: old, scopeID: "same-scope")
                let newHasher = CBv2BlockHasher(promptContractID: current, scopeID: "same-scope")
                #expect(oldHasher.maxLookupBlocks(tokenCount: tokens.count) == 1)
                #expect(oldHasher.chainHashes(tokens: tokens, maxBlocks: 1)
                    != newHasher.chainHashes(tokens: tokens, maxBlocks: 1))
            }
        }
    }

    private func identity(
        model: String? = String(repeating: "a", count: 64),
        prompt: String? = String(repeating: "b", count: 64),
        binary: String? = String(repeating: "c", count: 64),
        metallib: String? = String(repeating: "d", count: 64),
        os: String = "test-os",
        mtp: CBv2MTPConfig = .init(enabled: true),
        codec: String? = "qwen-test-v1",
        environment: [String: String] = [:],
        process: [String: String] = [:],
        storage: CompleteCheckpointStorageIdentity? = nil,
        native: [String: String] = [:]
    ) -> CBv2CompleteCheckpointIdentity? {
        PrefixCachePolicy.completeCheckpointIdentity(
            modelAggregateHash: model, promptContractID: prompt,
            binaryHash: binary, loadedMetallibHash: metallib, osVersion: os,
            mtpConfig: mtp, assistantCodecID: codec,
            environment: environment, processEnvironment: process, storage: storage, additionalNumerics: native)
    }

    @Test("Missing or malformed verified identities fail cold")
    func missingIdentity() {
        for invalid in [nil, "", "model-name", String(repeating: "a", count: 63),
            String(repeating: "G", count: 64), String(repeating: "A", count: 64),
            " " + String(repeating: "a", count: 64)] as [String?] {
            #expect(identity(model: invalid) == nil)
            #expect(identity(prompt: invalid) == nil)
            #expect(identity(binary: invalid) == nil)
            #expect(identity(metallib: invalid) == nil)
        }
        #expect(identity(os: "") == nil)
    }

    @Test("Attention blocks name the program, the Metal library and macOS that computed them")
    func attentionBlocksNameTheirBuild() {
        func epoch(_ binary: String?, _ metallib: String?, _ os: String) -> String {
            PrefixCachePolicy.attentionCheckpointEpoch(
                build: .init(binary: binary, metallib: metallib, osVersion: os), layout: "layout",
                environment: [:], processEnvironment: [:])
        }
        let (a, b, c) = (String(repeating: "a", count: 64), String(repeating: "b", count: 64), String(repeating: "c", count: 64))
        let base = epoch(a, b, "27.2")
        #expect(base == epoch(a, b, "27.2") && base.hasPrefix("layout|"))
        #expect(Set([base, epoch(c, b, "27.2"), epoch(a, c, "27.2"), epoch(b, a, "27.2"), epoch(a, b, "27.3")]).count == 5)
        // A hash that can't be read never matches a readable one, and never another process's.
        for missing in [nil, "", "unknown"] as [String?] {
            #expect(epoch(missing, b, "27.2") != base && epoch(a, missing, "27.2") != base)
            #expect(epoch(missing, b, "27.2") == epoch(missing, b, "27.2"))
        }
        let unreadable = PrefixCachePolicy.CheckpointBuild(binary: nil, metallib: b, osVersion: "27.2")
        #expect(unreadable.fields["build.binary"]?.hasPrefix("unreadable-") == true)
        #expect(PrefixCachePolicy.CheckpointBuild.current() == .current())
    }

    @Test("Artifact, codec and numerical changes cannot reuse a disk identity")
    func compatibilityBindings() throws {
        let base = try #require(identity())
        #expect(base.modelAggregateHash == String(repeating: "a", count: 64))
        #expect(base.promptContractID == String(repeating: "b", count: 64))
        #expect(base.buildID.count == 64)
        #expect(base.numericsFingerprint.count == 64)
        let replacement = String(repeating: "e", count: 64)
        #expect(identity(model: replacement) != base)
        #expect(identity(prompt: replacement) != base)
        #expect(identity(binary: replacement)?.buildID != base.buildID)
        #expect(identity(metallib: replacement)?.buildID != base.buildID)
        #expect(identity(os: "another-os")?.numericsFingerprint != base.numericsFingerprint)
        #expect(identity(codec: "qwen-test-v2")?.numericsFingerprint != base.numericsFingerprint)
        #expect(identity(codec: nil)?.numericsFingerprint != base.numericsFingerprint)
        #expect(identity(mtp: .init(enabled: false))?.numericsFingerprint != base.numericsFingerprint)
        #expect(identity(mtp: .init(enabled: true, fixedDraftTokens: 2))?.numericsFingerprint != base.numericsFingerprint)
        #expect(identity(mtp: .init(enabled: true, verificationMode: .serialTarget))?.numericsFingerprint != base.numericsFingerprint)
        #expect(identity(environment: ["MLX_METAL_FAST_SYNCH": "1"])?.numericsFingerprint != base.numericsFingerprint)
        #expect(identity(process: ["DARKBLOOM_QWEN_KERNEL": "1"])?.numericsFingerprint != base.numericsFingerprint)
    }

    @Test("Model optimization changes separate persistent checkpoint namespaces", arguments: SDKWave4LaunchAgentSwitchesTests.keys + [
        "DARKBLOOM_GEMMA4_IDLE_WAKE", "DARKBLOOM_GEMMA4_PARALLEL_ARGMAX",
        "DARKBLOOM_GEMMA4_RECT_ATTENTION", "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY",
        "DARKBLOOM_GEMMA4_CB_OPS", "DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS",
        "DARKBLOOM_GPTOSS_FUSED_GATE_UP",
        "DARKBLOOM_GPTOSS_COMPILED_EXPERTS",
        "DARKBLOOM_GPTOSS_PREFILL_OUTPUT",
        "DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL",
        "DARKBLOOM_GEMMA4_PREFILL_LAST_QUERY",
        "DARKBLOOM_GEMMA4_PREFILL_TAIL_MIN_CHUNK",
        "DARKBLOOM_GEMMA4_PREFILL_TAIL_ROWS",
        "DARKBLOOM_DIFFUSION_KERNEL_PROFILE",
        "DARKBLOOM_QWEN_MTP_MAX_DRAFT",
        "DARKBLOOM_QWEN36_DEMANDED_SHORT_CHECKPOINT",
        "DARKBLOOM_QWEN36_DEMANDED_LATEST_CHECKPOINT",
        "DARKBLOOM_QWEN4_BF16_HIDDEN",
        "DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD",
        "DARKBLOOM_QWEN4_GATHER_QMM",
        "DARKBLOOM_QWEN4_EXACT_ROUTER",
        "DARKBLOOM_QWEN4_BATCHED_QSA",
        "DARKBLOOM_NEMOTRON35_MTP_CAPTURE_VERIFY",
        "DARKBLOOM_NEMOTRON35_MTP_KV_ONLY_HISTORY",
        "DARKBLOOM_NEMOTRON35_MTP_BATCHED_M1",
        "DARKBLOOM_NEMOTRON35_MTP_WINDOW_SSM",
        "DARKBLOOM_NEMOTRON35_MTP_COMPILED_MOE",
        "DARKBLOOM_NEMOTRON35_MTP_MAX_DRAFT_TOKENS",
    ])
    func modelOptimizationChanges(key: String) throws {
        let base = try #require(identity())
        let optimized: String
        let rollback: String
        switch key {
        case "DARKBLOOM_GPTOSS_PREFILL_OUTPUT":
            optimized = "last"
            rollback = "full"
        case "DARKBLOOM_GEMMA4_PREFILL_TAIL_MIN_CHUNK":
            optimized = "128"
            rollback = "256"
        case "DARKBLOOM_QWEN_MTP_MAX_DRAFT", "DARKBLOOM_NEMOTRON35_MTP_MAX_DRAFT_TOKENS":
            optimized = "5"
            rollback = "4"
        default:
            optimized = "1"
            rollback = "0"
        }
        func namespace(_ value: CBv2CompleteCheckpointIdentity) -> String {
            SSDHybridCheckpointStoreFactory.namespace(modelId: "test-model", identity: value,
                backendLayout: CBv2CompleteCheckpointManifest.historicalAttentionLayout)
        }
        for processSetting in [false, true] {
            func configured(_ value: String) throws -> CBv2CompleteCheckpointIdentity {
                try #require(identity(
                    environment: processSetting ? [:] : [key: value],
                    process: processSetting ? [key: value] : [:]))
            }
            let epoch = PrefixCachePolicy.attentionCheckpointEpoch(layout: "layout",
                environment: processSetting ? [:] : [key: optimized],
                processEnvironment: processSetting ? [key: optimized] : [:])
            #expect(epoch != "layout")
            let enabled = try configured(optimized)
            let disabled = try configured(rollback)
            #expect(enabled.buildID == disabled.buildID && disabled.buildID == base.buildID)
            #expect(enabled.modelAggregateHash == disabled.modelAggregateHash)
            #expect(enabled.numericsFingerprint != disabled.numericsFingerprint)
            #expect(namespace(enabled) != namespace(disabled))
            #expect(namespace(enabled) != namespace(base))
            #expect(namespace(base) != namespace(disabled))
            #expect(try configured(rollback) == disabled)
        }
    }

    @Test("A kernel rollback cannot stage a checkpoint from the opted-in process")
    func kernelRollbackRestart() async throws {
        try await Device.withDefaultDevice(.cpu) {
            let on = try #require(identity(process: ["DARKBLOOM_RESIDUAL_RMS_NORM_M4": "1"]))
            let off = try #require(identity())
            let fixture = try SSDHybridCheckpointTestFixture(tokenCount: 257, identity: on)
            defer { fixture.remove() }
            let writer = try fixture.makeStore()
            #expect(try await fixture.donate(writer) == [256])
            await writer.closeAndWait()
            // Force the same directory and key, even though production also
            // separates directories. Verify the positive control before rollback.
            for (profile, expected) in [(on, true), (off, false)] {
                let reader = try fixture.makeStore(identity: profile)
                let result = await reader.stage(requestID: .init(7), request: fixture.request(),
                    reserveReadScratch: fixture.reserveReadScratch, makeImportPlan: fixture.plan)
                #expect(result.staged == expected)
                await reader.closeAndWait()
            }
        }
    }

    @Test("Fingerprints are ordered, unambiguous and independent of unrelated settings")
    func canonicalSettings() {
        let settings = ["MLX_TEST_A": "bc", "DARKBLOOM_CBV2_TEST_B": "d"]
        let reversed = Dictionary(uniqueKeysWithValues: settings.sorted { $0.key > $1.key })
        #expect(identity(environment: settings) == identity(environment: reversed))
        #expect(identity(environment: settings) != identity(process: settings))
        #expect(identity(environment: ["MLX_TEST_A": "bc"]) != identity(environment: ["MLX_TEST_Ab": "c"]))
        #expect(identity(environment: ["LOG_LEVEL": "debug", "UNRELATED_SECRET": "never-hashed"]) == identity())
        #expect(identity(process: ["HOME": "/different/home"]) == identity())
    }

    @Test("Terminal generated checkpoints bind their switch to identity without changing switch-off")
    func terminalGeneratedCheckpointIdentity() throws {
        let key = "DARKBLOOM_PREFIX_CHECKPOINT_GENERATED"
        let base = try #require(identity())
        let slotOn = try #require(identity(environment: [key: "1"]))
        let processOn = try #require(identity(process: [key: "1"]))
        #expect(base.numericsFingerprint != slotOn.numericsFingerprint)
        #expect(base.numericsFingerprint != processOn.numericsFingerprint)
        #expect(slotOn.numericsFingerprint == processOn.numericsFingerprint)
        for off in ["0", "false", "off", "no", "bogus"] {
            #expect(identity(environment: [key: off]) == base)
            #expect(identity(process: [key: off]) == base)
        }
        #expect(identity() == base)
    }

    @Test("Media-preparation and residency switches keep every checkpoint namespace", arguments: [
        EngineV2VisionPrefill.gemmaMediaPrepStreamEnvironmentKey,
        EngineV2VisionPrefill.mediaPrepStreamEnvironmentKey,
        FastBase64Media.environmentKey, FastImagePreparation.environmentKey,
        GemmaImageByImage.environmentKey,
        ImageResizeWarmup.environmentKey, CoreImageProgramFolder.repairKey,
        LaunchAgentForwardingRegistry.gemmaVisionFastPathKey,
        LaunchAgentForwardingRegistry.qwen4ImagePipelineKey,
        LaunchAgentForwardingRegistry.qwenVisionLayoutKey,
        Qwen4WiredResidency.environmentKey, Qwen4WiredResidency.heartbeatEnvironmentKey,
    ])
    func mediaPrepStreamSwitchesAreNotNumerics(key: String) throws {
        // Which GPU stream prepares media, or whether memory stays resident,
        // changes no numerics, so no switch may cold-start a model's checkpoints.
        #expect(!key.hasPrefix("DARKBLOOM_GEMMA4_"))
        let base = try #require(identity())
        for value in ["1", "0"] {
            #expect(identity(environment: [key: value]) == base)
            #expect(identity(process: [key: value]) == base)
        }
        let gemmaPrefixed = try #require(identity(process: ["DARKBLOOM_GEMMA4_MEDIA_PREP_STREAM": "1"]))
        #expect(gemmaPrefixed.numericsFingerprint != base.numericsFingerprint)
    }

    @Test("Native layout and prefill geometry bind independent fingerprint fields")
    func nativeContract() throws {
        let fields = ["layout": CBv2CompleteCheckpointManifest.diffusionBlockLayout, "prefillChunkSize": "512"]
        let base = try #require(identity(native: fields))
        #expect(base != identity())
        #expect(base == identity(native: Dictionary(uniqueKeysWithValues: fields.sorted { $0.key > $1.key })))
        #expect(base != identity(native: ["layout": fields["layout"]!, "prefillChunkSize": "256"]))
        #expect(base != identity(native: ["layout": "different", "prefillChunkSize": "512"]))
        #expect(identity(native: ["os": "native"]) != identity(os: "native"), "Additional keys cannot overwrite common fields")
    }

    @Test("actual backend, precision and page geometry separate disk namespaces")
    func storageNamespace() throws {
        let contiguous = try #require(CompleteCheckpointStorageIdentity(
            kind: .contiguous, layerDTypes: [.float16, .float32], pagedConfig: nil))
        let config = PagedKVPoolConfig(
            pageSize: 16, capacityBytes: 1 << 20, maxBufferLength: 1 << 20,
            segmentSizeBytes: 64 << 10, layerDTypes: [.float16, .float32])
        let paged = try #require(CompleteCheckpointStorageIdentity(
            kind: .paged, layerDTypes: [.float16, .float32], pagedConfig: config))
        let contiguousID = try #require(identity(storage: contiguous))
        let pagedID = try #require(identity(storage: paged))
        #expect(contiguousID != pagedID)
        let namespace = SSDHybridCheckpointStoreFactory.namespace(
            modelId: "model", identity: pagedID, backendLayout: paged.backendLayout)
        #expect(namespace != SSDHybridCheckpointStoreFactory.namespace(
            modelId: "model", identity: contiguousID, backendLayout: contiguous.backendLayout))
        #expect(SSDHybridCheckpointEnvelope.layoutEpoch(identity: pagedID, backendLayout: paged.backendLayout)
            != SSDHybridCheckpointEnvelope.layoutEpoch(identity: pagedID, backendLayout: contiguous.backendLayout))
        for change in 0 ..< 3 {
            var other = config
            if change == 0 { other.pageSize = 32 }
            if change == 1 { other.segmentSizeBytes = 128 << 10 }
            if change == 2 { other.layerDTypes = [.float32, .float16] }
            let storage = try #require(CompleteCheckpointStorageIdentity(
                kind: .paged, layerDTypes: other.layerDTypes!, pagedConfig: other))
            let changed = try #require(identity(storage: storage))
            #expect(changed != pagedID)
            #expect(SSDHybridCheckpointStoreFactory.namespace(
                modelId: "model", identity: changed, backendLayout: storage.backendLayout) != namespace)
        }
        #expect(CompleteCheckpointStorageIdentity(
            kind: .paged, layerDTypes: [.float16, .float16], pagedConfig: config) == nil)
        var fixed = config
        fixed.segmentSizeBytes = nil
        #expect(CompleteCheckpointStorageIdentity(
            kind: .paged, layerDTypes: [.float16, .float32], pagedConfig: fixed) == nil)
        var resized = config
        resized.capacityBytes *= 2
        let sameStorage = try #require(CompleteCheckpointStorageIdentity(
            kind: .paged, layerDTypes: [.float16, .float32], pagedConfig: resized))
        #expect(identity(storage: sameStorage) == pagedID)
    }
    @Test("Historical native owner maps and attention geometry bind the disk namespace")
    func historicalStorageNamespace() throws {
        let kinds = [
            CBv2LayerKind(attention: .slidingWindow(128), headDim: 64, kvHeads: 1, queryHeads: 2, modelLayerIndex: 2),
            CBv2LayerKind(attention: .full, hasSinks: true, headDim: 64, kvHeads: 1, queryHeads: 2, modelLayerIndex: 4),
            CBv2LayerKind(attention: .slidingWindow(128), sharesKVWithLayer: 0,
                          headDim: 64, kvHeads: 1, queryHeads: 2, modelLayerIndex: 6),
        ]
        let config = PagedKVPoolConfig(pageSize: 16, capacityBytes: 1 << 20,
            maxBufferLength: 1 << 20, segmentSizeBytes: 64 << 10, layerDTypes: Array(repeating: .float16, count: 3))
        func storage(_ kinds: [CBv2LayerKind], _ types: [DType] = Array(repeating: .float16, count: 3))
            -> CompleteCheckpointStorageIdentity?
        {
            var config = config
            config.layerDTypes = types
            return .init(kind: .paged, layerDTypes: types, pagedConfig: config, target: .historicalAttention(kinds))
        }
        let base = try #require(storage(kinds))
        #expect(base.backendLayout == CBv2CompleteCheckpointManifest.historicalAttentionLayout)
        #expect(base.fingerprintFields["storage.attention.2.owner"] == "0")
        #expect(base.fingerprintFields["storage.attention.1.modelLayer"] == "4")
        let baseID = try #require(identity(codec: nil, storage: base))
        let namespace = SSDHybridCheckpointStoreFactory.namespace(modelId: "target", identity: baseID,
                                                                  backendLayout: base.backendLayout)
        for change in 0 ..< 8 {
            var modified = kinds
            var types = Array(repeating: DType.float16, count: 3)
            switch change {
            case 0: modified[2].sharesKVWithLayer = nil
            case 1: modified[0].attention = .slidingWindow(256); modified[2].attention = .slidingWindow(256)
            case 2: modified[1].hasSinks = false
            case 3: modified[1].modelLayerIndex = 5
            case 4: modified[1].queryHeads = 4
            case 5: modified[1].headDim = 128
            case 6: modified[1].kvHeads = 2
            default: types[1] = .float32
            }
            let changedStorage = try #require(storage(modified, types))
            let changed = try #require(identity(codec: nil, storage: changedStorage))
            #expect(changed != baseID)
            #expect(SSDHybridCheckpointStoreFactory.namespace(modelId: "target", identity: changed,
                backendLayout: changedStorage.backendLayout) != namespace)
        }
        let recurrent = try #require(CompleteCheckpointStorageIdentity(
            kind: .paged, layerDTypes: config.layerDTypes!, pagedConfig: config))
        #expect(identity(codec: nil, storage: recurrent) != baseID)
        #expect(SSDHybridCheckpointEnvelope.layoutEpoch(identity: baseID, backendLayout: recurrent.backendLayout)
            != SSDHybridCheckpointEnvelope.layoutEpoch(identity: baseID, backendLayout: base.backendLayout))
        // The historical target payload does not disable Gemma's normal MTP.
        #expect(identity(mtp: .init(enabled: false), codec: nil, storage: base) != baseID)
        #expect(identity(mtp: .init(enabled: true, fixedDraftTokens: 2), codec: nil, storage: base) != baseID)
    }

    @Test("Resolved packed precision, recent band and assistant owner exemptions separate namespaces")
    func quantizedStorageNamespace() throws {
        let types: [DType] = [.bfloat16, .float32]
        let base = PagedKVPoolConfig(pageSize: 16, capacityBytes: 64 << 20,
            segmentSizeBytes: 64 << 10, layerDTypes: types, quantization: .init())
        func namespace(_ config: PagedKVPoolConfig) throws -> String {
            let storage = try #require(CompleteCheckpointStorageIdentity(kind: .paged,
                layerDTypes: types, pagedConfig: config))
            let resolved = try #require(identity(storage: storage))
            return SSDHybridCheckpointStoreFactory.namespace(modelId: "target",
                identity: resolved, backendLayout: storage.backendLayout)
        }
        let balanced = try namespace(base)
        let storage = try #require(CompleteCheckpointStorageIdentity(kind: .paged,
            layerDTypes: types, pagedConfig: base))
        #expect(storage.backendLayout == CBv2CompleteCheckpointManifest.quantizedPagedLayout)
        #expect(storage.fingerprintFields["storage.quantization"] == base.quantization?.identity)
        for change in 0 ..< 5 {
            var other = base
            switch change {
            case 0: other.quantization = nil
            case 1: other.quantization = .init(keyBits: 8, valueBits: 4)
            case 2: other.quantization = .init(keyBits: 8, valueBits: 8)
            case 3: other.quantization = .init(recentTokenCount: 64)
            default: other.nativeLayerIndices = [1]
            }
            #expect(try namespace(other) != balanced)
        }
        var resized = base
        resized.capacityBytes *= 2
        #expect(try namespace(resized) == balanced, "Capacity does not change numerical storage compatibility")
    }

    @Test("Historical eligibility refuses incompatible native mappings and storage")
    func historicalStorageRefusal() {
        let window = CBv2LayerKind(attention: .slidingWindow(128), headDim: 64, kvHeads: 1, queryHeads: 2)
        let kinds = [window, CBv2LayerKind(attention: .slidingWindow(128), sharesKVWithLayer: 0,
                                         headDim: 64, kvHeads: 1, queryHeads: 2)]
        let config = PagedKVPoolConfig(capacityBytes: 1 << 20, segmentSizeBytes: 64 << 10,
                                       layerDTypes: [.float16, .float16])
        for change in 0 ..< 6 {
            var modified = kinds
            switch change {
            case 0: modified[1].sharesKVWithLayer = 1
            case 1: modified[1].sharesKVWithLayer = 2
            case 2: modified[1].attention = .full
            case 3: modified[0].isBidirectional = true
            case 4: modified[1].modelLayerIndex = 0
            default: modified[0].headDim = 32
            }
            #expect(CompleteCheckpointStorageIdentity(kind: .paged, layerDTypes: [.float16, .float16],
                pagedConfig: config, target: .historicalAttention(modified)) == nil)
        }
        #expect(CompleteCheckpointStorageIdentity(kind: .contiguous, layerDTypes: [.float16, .float16],
            pagedConfig: nil, target: .historicalAttention(kinds))?.backendLayout
                == CBv2CompleteCheckpointManifest.nativeContiguousHistoricalLayout)
        #expect(CompleteCheckpointStorageIdentity(kind: .paged, layerDTypes: [.float16, .float32],
            pagedConfig: config, target: .historicalAttention(kinds)) == nil)
    }

}
