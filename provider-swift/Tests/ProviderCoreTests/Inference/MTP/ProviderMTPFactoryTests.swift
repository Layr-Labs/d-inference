import Foundation
import Crypto
import MLX
import MLXLLM
import MLXLMCommon
import MLXNN
import MLXVLM
import Testing
@testable import ProviderCore
import ProviderCoreFoundation

private struct MTPFactoryTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [0] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [0] }
}

private final class MTPFactoryTarget: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }
    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private struct MTPFactoryProcessor: UserInputProcessor {
    func prepare(input: UserInput) async throws -> LMInput { throw CancellationError() }
}

private func mtpFactoryContainer(
    _ target: any LanguageModel = MTPFactoryTarget()
) -> ModelContainer {
    ModelContainer(context: ModelContext(
        configuration: ModelConfiguration(id: "test/mtp-factory"),
        model: target,
        processor: MTPFactoryProcessor(),
        tokenizer: MTPFactoryTokenizer()))
}

private func mtpFactoryVLM() throws -> MLXVLM.Gemma4 {
    let data = Data(
        """
        {
          "model_type": "gemma4",
          "text_config": {
            "hidden_size": 32,
            "num_hidden_layers": 2,
            "num_attention_heads": 2,
            "num_key_value_heads": 1,
            "head_dim": 8,
            "global_head_dim": 8,
            "intermediate_size": 64,
            "vocab_size": 128,
            "sliding_window": 16,
            "layer_types": ["sliding_attention", "full_attention"],
            "tie_word_embeddings": true,
            "hidden_size_per_layer_input": 0,
            "vocab_size_per_layer_input": 0,
            "num_kv_shared_layers": 0,
            "use_double_wide_mlp": false,
            "enable_moe_block": false,
            "use_bidirectional_attention": "vision"
          },
          "vision_config": {
            "hidden_size": 16,
            "intermediate_size": 32,
            "num_hidden_layers": 1,
            "num_attention_heads": 2,
            "num_key_value_heads": 2,
            "head_dim": 8,
            "patch_size": 8,
            "position_embedding_size": 64,
            "default_output_length": 4,
            "pooling_kernel_size": 2
          }
        }
        """.utf8)
    return MLXVLM.Gemma4(
        try JSONDecoder().decode(MLXVLM.Gemma4Configuration.self, from: data))
}

private func mtpFactoryArtifact() throws -> SpecDecArtifact {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("provider-mtp-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(#"{"model_type":"gemma4_assistant"}"#.utf8)
        .write(to: directory.appendingPathComponent("config.json"))
    try Data(repeating: 0x5a, count: 4096)
        .write(to: directory.appendingPathComponent("model.safetensors"))
    return try #require(SpecDecStore.inspectLocalArtifact(path: directory.path))
}

private func mtpSHA256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func mtpCatalogArtifact() throws -> SpecDecArtifact {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("provider-mtp-catalog-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let config = Data(#"{"model_type":"gemma4_assistant"}"#.utf8)
    let weights = Data(repeating: 0x6b, count: 4096)
    try config.write(to: directory.appendingPathComponent("config.json"))
    try weights.write(to: directory.appendingPathComponent("model.safetensors"))
    var aggregate = SHA256()
    for data in [config, weights] {
        SHA256.hash(data: data).withUnsafeBytes { aggregate.update(bufferPointer: $0) }
    }
    let prefix = "v2-specdec/provider-factory/v1"
    let manifest = ModelManifest(
        schemaVersion: 1,
        modelID: "darkbloom/gemma4-assistant",
        version: "v1",
        r2Prefix: prefix,
        aggregateSHA256: aggregate.finalize().map { String(format: "%02x", $0) }.joined(),
        totalSizeBytes: Int64(config.count + weights.count),
        fileCount: 2,
        files: [
            .init(
                path: "config.json", sizeBytes: Int64(config.count),
                sha256: mtpSHA256(config), role: "config"),
            .init(
                path: "model.safetensors", sizeBytes: Int64(weights.count),
                sha256: mtpSHA256(weights), role: "weight"),
        ],
        createdAt: Date(timeIntervalSince1970: 0))
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    let manifestData = try encoder.encode(manifest)
    try manifestData.write(to: directory.appendingPathComponent("manifest.json"))
    let reference = SpecDecArtifactReference(
        r2Prefix: prefix,
        manifestSHA256: mtpSHA256(manifestData),
        expectedTotalBytes: UInt64(manifest.totalSizeBytes),
        expectedFileCount: manifest.fileCount,
        maximumFileCount: 8,
        allowedFileRoles: ["config", "weight"],
        configSHA256: mtpSHA256(config),
        revision: manifest.version,
        huggingFaceArtifact: nil)
    let verification = try SpecDecStore.verifyPublishedArtifact(
        at: directory, reference: reference).get()
    return SpecDecArtifact(
        directory: directory,
        source: .catalog,
        revision: manifest.version,
        artifactBytes: verification.artifactBytes,
        residentBytes: SpecDecLimits.residentEstimate(
            artifactBytes: verification.artifactBytes),
        manifestSHA256: verification.manifestSHA256,
        catalogReference: reference)
}

private final class MTPFactoryPrepared: CBv2MTPPreparedCapture {}
private class MTPFactoryDrafter: CBv2MTPDrafter, @unchecked Sendable {
    func prepare(rows: [CBv2MTPRowCapture]) -> CBv2MTPPreparedCapture {
        MTPFactoryPrepared()
    }
    func draftStep(
        tokens: MLXArray, hidden: MLXArray, prepared: CBv2MTPPreparedCapture
    ) -> (tokens: MLXArray, hidden: MLXArray) {
        (tokens, hidden)
    }
}

private final class MTPFactoryIdentityRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ObjectIdentifier?
    private var calls = 0
    func record(_ target: any LanguageModel) {
        lock.withLock {
            value = ObjectIdentifier(target)
            calls += 1
        }
    }
    var snapshot: (ObjectIdentifier?, Int) { lock.withLock { (value, calls) } }
}

private struct MTPFactoryRecordingLoader: ProviderMTPAssistantLoading {
    let recorder: MTPFactoryIdentityRecorder
    let failure: ProviderMTPAssistantLoadError?

    func loadAndBind(
        artifact: SpecDecArtifact, target: any LanguageModel
    ) async throws -> ProviderMTPAssistantHandle {
        recorder.record(target)
        if let failure { throw failure }
        return ProviderMTPAssistantHandle(
            owner: Module(), drafter: MTPFactoryDrafter())
    }
}

private actor MTPFreshProcessCatalog: SpecDecCatalogLooking {
    let modelValue: CatalogModel
    private var warmed = false

    init(model: CatalogModel) { self.modelValue = model }

    func cachedModel(id: String) -> CatalogModel? { warmed ? modelValue : nil }

    func model(id: String) async throws -> CatalogModel? {
        warmed = true
        return modelValue
    }
}

@Suite("Provider MTP target/assistant preparation")
struct ProviderMTPFactoryTests {
    @Test("fresh-process catalog prewarm activates a verified cached assistant on first load")
    func freshProcessCachedCatalogAssistantActivates() async throws {
        let staged = try mtpCatalogArtifact()
        defer { try? FileManager.default.removeItem(at: staged.directory) }
        let reference = try #require(staged.catalogReference)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("provider-mtp-fresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let published = SpecDecStore.artifactDirectory(
            root: root, r2Prefix: reference.r2Prefix)
        try FileManager.default.moveItem(at: staged.directory, to: published)

        let model = CatalogModel(
            id: "gemma-4-test", s3Name: "unused", displayName: "Gemma", sizeGb: 1,
            metadata: ["spec_dec": .object([
                ("r2_prefix", .string(reference.r2Prefix)),
                ("manifest_sha256", .string(reference.manifestSHA256)),
                ("total_size_bytes", .int(Int64(reference.expectedTotalBytes))),
                ("file_count", .int(Int64(reference.expectedFileCount))),
                ("max_file_count", .int(Int64(reference.maximumFileCount))),
                ("allowed_file_types", .array([.string("config"), .string("weight")])),
                ("config_sha256", .string(reference.configSHA256)),
                ("revision", .string(reference.revision)),
            ])])
        let catalog = MTPFreshProcessCatalog(model: model)
        let funnel = SpecDecArtifactFunnel(
            resolver: SpecDecResolver(storeRoot: root), catalog: catalog)

        #expect(await funnel.prewarmCatalog(modelId: model.id, timeout: .seconds(1)))
        let preparation = await funnel.prepare(.init(
            modelId: model.id, modelType: "gemma4", enabled: true,
            localPath: nil, allowDownload: true, environment: [:]))
        #expect(preparation.artifact?.source == .catalog)

        let recorder = MTPFactoryIdentityRecorder()
        let prepared = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: model.id,
            isVLM: false,
            container: mtpFactoryContainer(),
            specDecPreparation: preparation,
            assistantLoader: MTPFactoryRecordingLoader(recorder: recorder, failure: nil))
        #expect(prepared.mtpStatus.active)
        #expect(prepared.assistant != nil)
        #expect(recorder.snapshot.1 == 1)
        prepared.assistant?.release()
        await funnel.shutdown()
    }

    @Test("one exact serving target instance is handed to assistant loader")
    func exactTargetInstance() async throws {
        let target = MTPFactoryTarget()
        let recorder = MTPFactoryIdentityRecorder()
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        let prepared = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-test",
            isVLM: false,
            container: mtpFactoryContainer(target),
            specDecPreparation: .init(
                artifact: artifact, status: .candidate(artifact)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: recorder, failure: nil))
        #expect(recorder.snapshot.0 == ObjectIdentifier(target))
        #expect(recorder.snapshot.1 == 1)
        #expect(ObjectIdentifier(prepared.servingModel) == ObjectIdentifier(target))
        #expect(prepared.mtpStatus.active)
        #expect(prepared.assistantBytes == artifact.residentBytes)
    }

    @Test("Gemma 4 VLM hands its owned text tower directly to CBv2 and MTP")
    func vlmOwnedTargetIdentity() async throws {
        let vlm = try mtpFactoryVLM()
        let container = mtpFactoryContainer(vlm)
        let recorder = MTPFactoryIdentityRecorder()
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }

        let prepared = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-vlm-test",
            isVLM: true,
            container: container,
            specDecPreparation: .init(
                artifact: artifact, status: .candidate(artifact)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: recorder, failure: nil))

        let ownedID = ObjectIdentifier(vlm.textModel)
        #expect(ObjectIdentifier(prepared.servingModel) == ownedID)
        #expect(recorder.snapshot.0 == ownedID)
        #expect(recorder.snapshot.1 == 1)
        #expect(prepared.mtpStatus.active)

        let recovered = try await EngineV2SlotFactory.prepareRecoveryModel(
            modelId: "gemma-4-vlm-test",
            isVLM: true,
            container: container,
            previousArtifact: prepared.mtpArtifact,
            previousStatus: prepared.mtpStatus,
            assistant: prepared.assistant)
        #expect(ObjectIdentifier(recovered.servingModel) == ownedID)
        let recoveredAssistant = try #require(recovered.assistant)
        let preparedAssistant = try #require(prepared.assistant)
        #expect(recoveredAssistant === preparedAssistant)
        #expect(recovered.mtpStatus.active)
    }

    /// The upgrade's backend reuses the load's native KV observation, which is
    /// keyed by this identity, instead of probing the module an engine serves.
    @Test("the MTP upgrade prepares the same Gemma 4 module as the target-only load")
    func upgradeServesTheLoadedModule() async throws {
        let vlm = try mtpFactoryVLM()
        let container = mtpFactoryContainer(vlm)
        let recorder = MTPFactoryIdentityRecorder()
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }

        let loaded = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-vlm-test",
            isVLM: true,
            container: container,
            specDecPreparation: .init(
                artifact: nil,
                status: .disabled(.configDisabled, configured: false)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: recorder, failure: nil))
        let upgrade = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-vlm-test",
            isVLM: true,
            container: container,
            specDecPreparation: .init(
                artifact: artifact, status: .candidate(artifact)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: recorder, failure: nil))

        #expect(loaded.assistant == nil)
        #expect(upgrade.mtpStatus.active)
        #expect(upgrade.servingModel === loaded.servingModel)
        #expect(ObjectIdentifier(upgrade.servingModel) == ObjectIdentifier(vlm.textModel))
    }

    @Test("recovery fallback preserves the new target and the precise inactive reason")
    func recoveryFallbackReasons() async throws {
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        let prepared = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-test", isVLM: false,
            container: mtpFactoryContainer(),
            specDecPreparation: .init(artifact: artifact, status: .candidate(artifact)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: MTPFactoryIdentityRecorder(), failure: nil))
        defer { prepared.assistant?.release() }
        let replacement = MTPFactoryTarget()
        let container = mtpFactoryContainer(replacement)
        let disabled = MTPActivationStatus.disabled(.configDisabled, configured: false)
        for (status, assistant, expected) in [
            (disabled, nil, MTPFallbackReason.configDisabled),
            (prepared.mtpStatus, nil, .engineInactive),
            (prepared.mtpStatus, prepared.assistant, .assistantTargetIncompatible),
        ] {
            let recovered = try await EngineV2SlotFactory.prepareRecoveryModel(
                modelId: "gemma-4-test", isVLM: false, container: container,
                previousArtifact: artifact, previousStatus: status, assistant: assistant)
            #expect(ObjectIdentifier(recovered.servingModel) == ObjectIdentifier(replacement))
            #expect(recovered.assistant == nil)
            #expect(recovered.mtpArtifact == nil)
            #expect(recovered.assistantBytes == 0)
            #expect(recovered.mtpStatus.reason == expected)
            #expect(recovered.mtpStatus.configured == status.configured)
        }
    }

    @Test("VLM resolution fails loud for an unsupported wrapper")
    func unsupportedVLMWrapperRefuses() {
        #expect(throws: EngineV2ProductionError.self) {
            _ = try EngineV2Factory.directServingModel(
                model: MTPFactoryTarget(), isVLM: true)
        }
    }

    @Test("assistant load and bind failures are stable target-only fallbacks")
    func loadAndBindFallbacks() async throws {
        for failure in [
            ProviderMTPAssistantLoadError.loadFailed("fixture"),
            ProviderMTPAssistantLoadError.bindFailed("fixture"),
        ] {
            let recorder = MTPFactoryIdentityRecorder()
            let artifact = try mtpFactoryArtifact()
            defer { try? FileManager.default.removeItem(at: artifact.directory) }
            let prepared = try await EngineV2SlotFactory.prepareProductionModel(
                modelId: "gemma-4-test",
                isVLM: false,
                container: mtpFactoryContainer(),
                specDecPreparation: .init(
                    artifact: artifact, status: .candidate(artifact)),
                assistantLoader: MTPFactoryRecordingLoader(
                    recorder: recorder, failure: failure))
            #expect(prepared.assistant == nil)
            #expect(prepared.assistantBytes == 0)
            #expect(prepared.mtpStatus.reason == failure.reason)
        }
    }

    @Test("drafter-required verification policy disables rectangular scoring")
    func requiredVerificationPolicy() {
        final class SerialDrafter: CBv2MTPDrafter {
            var requiredVerificationMode: CBv2MTPVerificationMode? { .serialTarget }
            func prepare(rows: [CBv2MTPRowCapture]) -> CBv2MTPPreparedCapture {
                MTPFactoryPrepared()
            }
            func draftStep(
                tokens: MLXArray, hidden: MLXArray, prepared: CBv2MTPPreparedCapture
            ) -> (tokens: MLXArray, hidden: MLXArray) {
                (tokens, hidden)
            }
        }
        let policy = providerMTPVerificationPolicy(
            for: SerialDrafter(), automaticRectangularTokens: 8)
        #expect(policy.mode == .serialTarget)
        #expect(policy.automaticRectangularTokens == 0)

        let automatic = providerMTPVerificationPolicy(
            for: MTPFactoryDrafter(), automaticRectangularTokens: 8)
        #expect(automatic.mode == .automatic)
        #expect(automatic.automaticRectangularTokens == 8)
    }

    @Test("ordinary assistant verification retains the configured rectangular bound")
    func automaticProductionVerification() {
        for bound in [0, 4, 8] {
            let policy = providerMTPVerificationPolicy(
                for: MTPFactoryDrafter(), automaticRectangularTokens: bound)
            #expect(policy.mode == .automatic && policy.automaticRectangularTokens == bound)
        }
        let absent = providerMTPVerificationPolicy(for: nil, automaticRectangularTokens: 8)
        #expect(absent.mode == .automatic)
    }

    @Test("cached catalog bytes are revalidated on every load and rebuild")
    func cachedCatalogCorruptionFallsBackBeforeLoader() async throws {
        let artifact = try mtpCatalogArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        let firstRecorder = MTPFactoryIdentityRecorder()
        let first = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-test",
            isVLM: false,
            container: mtpFactoryContainer(),
            specDecPreparation: .init(
                artifact: artifact, status: .candidate(artifact)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: firstRecorder, failure: nil))
        #expect(first.assistant != nil)
        #expect(firstRecorder.snapshot.1 == 1)
        first.assistant?.release()

        let weightURL = artifact.directory.appendingPathComponent("model.safetensors")
        var corrupted = try Data(contentsOf: weightURL)
        corrupted[corrupted.startIndex] ^= 0xff
        try corrupted.write(to: weightURL)

        let rebuildRecorder = MTPFactoryIdentityRecorder()
        let rebuilt = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-test",
            isVLM: false,
            container: mtpFactoryContainer(),
            specDecPreparation: .init(
                artifact: artifact, status: .candidate(artifact)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: rebuildRecorder, failure: nil))
        #expect(rebuilt.assistant == nil)
        #expect(rebuilt.assistantBytes == 0)
        #expect(rebuilt.mtpStatus.reason == .warmArtifactCorrupt)
        #expect(rebuildRecorder.snapshot.1 == 0)
    }

    @Test("local override growth after admission falls back before loader")
    func localGrowthFallsBackBeforeLoader() async throws {
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        let weightURL = artifact.directory.appendingPathComponent("model.safetensors")
        let handle = try FileHandle(forWritingTo: weightURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0xff]))
        try handle.close()

        let recorder = MTPFactoryIdentityRecorder()
        let prepared = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-test",
            isVLM: false,
            container: mtpFactoryContainer(),
            specDecPreparation: .init(
                artifact: artifact, status: .candidate(artifact)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: recorder, failure: nil))
        #expect(prepared.assistant == nil)
        #expect(prepared.assistantBytes == 0)
        #expect(prepared.mtpStatus.reason == .localArtifactInvalid)
        #expect(recorder.snapshot.1 == 0)
    }

    @Test("local override same-size weight mutation falls back before loader")
    func localSameSizeMutationFallsBackBeforeLoader() async throws {
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        let weightURL = artifact.directory.appendingPathComponent("model.safetensors")
        var weights = try Data(contentsOf: weightURL)
        weights[weights.startIndex] ^= 0xff
        try weights.write(to: weightURL)

        let recorder = MTPFactoryIdentityRecorder()
        let prepared = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-test",
            isVLM: false,
            container: mtpFactoryContainer(),
            specDecPreparation: .init(
                artifact: artifact, status: .candidate(artifact)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: recorder, failure: nil))
        #expect(prepared.assistant == nil)
        #expect(prepared.assistantBytes == 0)
        #expect(prepared.mtpStatus.reason == .localArtifactInvalid)
        #expect(recorder.snapshot.1 == 0)
    }

    @Test("real loader rejects non-Gemma target without touching artifact files")
    func realLoaderTargetMismatchFailsOpen() async throws {
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        let prepared = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-test",
            isVLM: false,
            container: mtpFactoryContainer(),
            specDecPreparation: .init(
                artifact: artifact, status: .candidate(artifact)))
        #expect(prepared.assistant == nil)
        #expect(prepared.mtpStatus.reason == .assistantTargetIncompatible)
    }

    @Test("default-off preparation is identity and never calls loader")
    func defaultOffIdentity() async throws {
        let recorder = MTPFactoryIdentityRecorder()
        let prepared = try await EngineV2SlotFactory.prepareProductionModel(
            modelId: "gemma-4-test",
            isVLM: false,
            container: mtpFactoryContainer(),
            specDecPreparation: .init(
                artifact: nil,
                status: .disabled(.configDisabled, configured: false)),
            assistantLoader: MTPFactoryRecordingLoader(
                recorder: recorder, failure: nil))
        #expect(prepared.assistant == nil)
        #expect(prepared.mtpStatus == .disabled(.configDisabled, configured: false))
        #expect(recorder.snapshot.1 == 0)
    }

    @Test("bridge exposes stable read-only activation snapshot")
    func publicStatusSnapshot() async throws {
        let bridge = makeInertStubBridge(modelId: "gemma-4-status").bridge
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        await bridge.configureMTPStatus(
            MTPActivationStatus.candidate(artifact).fallingBack(.assistantLoadFailed),
            metricsInterval: .zero)
        let snapshot = await bridge.mtpStatusSnapshot()
        #expect(snapshot.configured)
        #expect(!snapshot.active)
        #expect(snapshot.fallbackReason == .assistantLoadFailed)
        #expect(snapshot.assistantSource == .local)
        #expect(snapshot.assistantRevision == artifact.revision)
        #expect(snapshot.assistantArtifactBytes == artifact.artifactBytes)
        #expect(snapshot.assistantResidentBytes == 0)
        #expect(snapshot.selectedDepth == 0)
        #expect(snapshot.proposedTokens == 0)
        await bridge.shutdown()
    }

    @Test("bridge and bundle explicitly release engine and assistant ownership")
    func explicitLifetimeRelease() async throws {
        var engine: InertStubEngine? = InertStubEngine()
        weak var weakEngine = engine
        let bridge = EngineV2Bridge(
            engine: try #require(engine),
            modelId: "gemma-4-lifetime",
            tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            eosTokenIds: [])
        engine = nil

        var owner: NSObject? = NSObject()
        weak var weakOwner = owner
        let assistant = ProviderMTPAssistantHandle(
            owner: try #require(owner), drafter: MTPFactoryDrafter())
        owner = nil
        let artifact = try mtpFactoryArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        let bundle = ProviderEngineBundle(
            bridge: bridge,
            assistant: assistant,
            assistantBytes: artifact.residentBytes,
            mtpArtifact: artifact,
            mtpStatus: .candidate(artifact).activated(
                assistantBytes: artifact.residentBytes))

        #expect(weakEngine != nil)
        #expect(weakOwner != nil)
        await bridge.shutdown()
        bundle.releaseAssistant()
        #expect(weakEngine == nil)
        #expect(weakOwner == nil)
    }
}

private final class MTPTableTarget: Module, LanguageModel {
    @ModuleInfo(key: "embed_tokens") var embedTokens = Embedding(embeddingCount: 16, dimensions: 4)
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    init(head: Int? = nil) {
        _lmHead.wrappedValue = head.map { Linear(4, $0, bias: false) }
    }

    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }
    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private final class MTPTableAssistant: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    init(rows: Int, head: Int?) {
        _embedTokens.wrappedValue = Embedding(embeddingCount: rows, dimensions: 4)
        _lmHead.wrappedValue = head.map { Linear(4, $0, bias: false) }
    }
}

/// An owner that states its own token tables instead of holding them as modules.
private final class MTPStatedTableOwner: CBv2MTPAssistantTokenTableProviding {
    let cbv2AssistantTokenTables: CBv2TokenTables
    init(rows: Int, drafts: Int) {
        cbv2AssistantTokenTables = CBv2TokenTables(directRowCounts: [rows], logitsWidth: drafts)
    }
}

extension ProviderMTPFactoryTests {
    @Test("an assistant's own token tables must cover the target's ids and draft none past them")
    func assistantTokenTables() throws {
        func check(_ owner: AnyObject) throws {
            try ProviderMTPAssistantHandle(owner: owner, drafter: MTPFactoryDrafter())
                .requireTokenTables(fitting: MTPTableTarget())
        }
        try check(MTPTableAssistant(rows: 16, head: nil))
        try check(MTPTableAssistant(rows: 20, head: 16))
        // Embedded heads hold no tables of their own and use the target's.
        try check(Module())
        try check(Linear(4, 4))
        #expect(throws: ProviderMTPAssistantLoadError.self) { try check(MTPTableAssistant(rows: 15, head: nil)) }
        #expect(throws: ProviderMTPAssistantLoadError.self) { try check(MTPTableAssistant(rows: 16, head: 17)) }
        // The target samples 16 ids (its tied head): stated tables need a row for each, and
        // drafts must be among them.
        try check(MTPStatedTableOwner(rows: 16, drafts: 16))
        try check(MTPStatedTableOwner(rows: 20, drafts: 12))
        #expect(throws: ProviderMTPAssistantLoadError.self) { try check(MTPStatedTableOwner(rows: 15, drafts: 15)) }
        #expect(throws: ProviderMTPAssistantLoadError.self) { try check(MTPStatedTableOwner(rows: 20, drafts: 17)) }
        #expect(throws: ProviderMTPAssistantLoadError.self) { try check(MTPStatedTableOwner(rows: 16, drafts: 0)) }
        // An owner that neither is a module nor states its tables shows nothing to check.
        #expect(throws: ProviderMTPAssistantLoadError.self) { try check(NSObject()) }

        // A target with 16 input rows that samples only 12 ids: drafts must be among those 12.
        func checkNarrow(_ owner: AnyObject) throws {
            try ProviderMTPAssistantHandle(owner: owner, drafter: MTPFactoryDrafter())
                .requireTokenTables(fitting: MTPTableTarget(head: 12))
        }
        try checkNarrow(MTPTableAssistant(rows: 16, head: 12))
        try checkNarrow(MTPStatedTableOwner(rows: 12, drafts: 12))
        #expect(throws: ProviderMTPAssistantLoadError.self) { try checkNarrow(MTPTableAssistant(rows: 16, head: 16)) }
        #expect(throws: ProviderMTPAssistantLoadError.self) { try checkNarrow(MTPStatedTableOwner(rows: 16, drafts: 13)) }
    }

    @Test("an assistant loads from the bytes checked against the digests that admitted it")
    func verifiedAssistantFiles() throws {
        let artifact = try mtpCatalogArtifact()
        defer { try? FileManager.default.removeItem(at: artifact.directory) }
        let files = try SpecDecStore.readVerifiedFiles(of: artifact)
        #expect(files.configuration == Data(#"{"model_type":"gemma4_assistant"}"#.utf8))
        #expect(files.safetensors == [Data(repeating: 0x6b, count: 4096)])

        try Data(repeating: 0x6c, count: 4096).write(
            to: artifact.directory.appendingPathComponent("model.safetensors"))
        #expect { try SpecDecStore.readVerifiedFiles(of: artifact) } throws: { error in
            (error as? SpecDecStore.VerificationError)?.reason == .fileDigestMismatch
        }
        try Data("{}".utf8).write(to: artifact.directory.appendingPathComponent("manifest.json"))
        #expect(throws: SpecDecStore.VerificationError.self) { try SpecDecStore.readVerifiedFiles(of: artifact) }
        #expect(throws: SpecDecStore.VerificationError.self) {
            try SpecDecStore.readVerifiedFiles(of: SpecDecArtifact(
                directory: artifact.directory, source: .inline, revision: "inline", artifactBytes: 1,
                residentBytes: 1, manifestSHA256: nil))
        }
    }
}

@Test func statefulDrafterPrefixRequirements() {
    func blocks(_ stateful: Bool, _ restores: Bool, _ enabled: Bool, _ env: [String: String] = [:]) -> Bool {
        EngineV2Factory.blocksAttentionPrefixReuse(stateful: stateful, restoresPrefix: restores,
            enabled: enabled, environment: env)
    }
    #expect(blocks(true, false, true))
    #expect(!blocks(true, true, true))
    #expect(!blocks(false, false, true))
    #expect(!blocks(true, false, false))
    #expect(!blocks(true, false, true, ["DARKBLOOM_MTP_STATEFUL_PREFIX_GUARD": "0"]))
}

@Test func gemmaRejectsUnboundDFlash() throws {
    try ProductionProviderMTPAssistantLoader.requireSupportedGemmaConfiguration(
        Data(#"{"model_type":"gemma4_assistant"}"#.utf8))
    for config in [#"{"architectures":["DFlashDraftModel"]}"#, #"{"dflash_config":{}}"#] {
        #expect(throws: ProviderMTPAssistantLoadError.self) {
            try ProductionProviderMTPAssistantLoader.requireSupportedGemmaConfiguration(Data(config.utf8))
        }
    }
}
