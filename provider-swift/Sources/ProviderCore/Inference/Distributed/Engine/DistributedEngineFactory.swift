import Foundation
import MLXLMCommon
import MLXVLM
import DarkbloomClusterProtocol

/// Explicit opt-in only. The caller starts and verifies its owner and supplies
/// a tokenizer; these factories never load a local model container or weights.
public enum DistributedEngineFactory {
    /// The cluster output allowance; the bridge also clamps it to the model's
    /// advertised output maximum and the request's remaining context.
    public static let defaultOutputTokens = ClusterWorkerLimits.outputTokens

    /// What a request that omits `max_tokens` asks of a pair: the cluster
    /// default, at most the output limit its mode serves, cut by the bridge to
    /// the context the prompt leaves (`EngineV2Translation.defaultOutputTokens`).
    /// The pair's bridge and both local APIs default to it.
    static func defaultMaxTokens(_ profile: DistributedResidentExecutionProfile) -> Int {
        min(defaultOutputTokens, profile.served.outputTokens)
    }

    public static func makeBridge(
        owner: any DistributedResidentExecutionOwner,
        expectedIdentity: DistributedResidentIdentity,
        profile: DistributedResidentExecutionProfile,
        tokenizer: TokenizerHandle,
        eosTokenIDs: Set<Int>,
        firstTokenBudgetPolicy: DistributedFirstTokenBudgetPolicy? = nil,
        publicModelID: String? = nil,
        residentPrefixEvidence: ResidentPrefixCacheEvidence? = nil,
        modelType: String? = nil,
        modelDirectory: URL? = nil,
        pairTelemetry: DistributedPairTelemetryContext? = nil,
        mediaHostBudget: GlobalKVCacheBudget? = nil
    ) throws -> EngineV2Bridge {
        if let publicModelID { try validatePublicModelID(publicModelID) }
        try ClusterModelFeaturePolicy.requireReady(owner.readiness(), identity: expectedIdentity, profile: profile)
        if profile.id == ClusterMiMoImageCandidate.profileID {
            guard modelType == "mimo_v2",expectedIdentity.modelID == ClusterMiMoImageCandidate.runtimeModelID,
                  expectedIdentity.artifactSHA256 == ClusterMiMoImageCandidate.artifactSHA256,
                  expectedIdentity.configurationSHA256 == ClusterMiMoImageCandidate.configurationSHA256 else {
                throw DistributedEngineError.invalidConfiguration("Private image profile does not bind the actual installed MiMo model")
            }
        }
        let modelID = publicModelID ?? expectedIdentity.modelID
        // Product parity: the single-Mac slot's stop set, from the same files
        // by the same rules (`EngineV2SlotFactory`).
        let stopTokenIDs = productStopTokenIDs(installed: eosTokenIDs, modelID: modelID, modelType: modelType,
                                               modelDirectory: modelDirectory, tokenizer: tokenizer)
        guard stopTokenIDs.allSatisfy({ 0 <= $0 && $0 < profile.vocabularySize }) else {
            throw DistributedEngineError.invalidConfiguration("invalid EOS vocabulary")
        }
        try firstTokenBudgetPolicy?.validate(maximumPromptTokens: profile.maxPromptTokens)
        let engine = try DistributedCBv2Engine(
            owner: owner, expectedIdentity: expectedIdentity,
            profile: profile, detokenizers: IncrementalDetokenization.makeDetokenizerFactory(
                tokenizer: tokenizer.inner),
            requestObserver: pairTelemetry?.observer() ?? DistributedRequestObservation.log)
        // The owner performs atomic per-peer admission. Parent MLX counters do
        // not measure remote allocations, so no invented parent byte charges are
        // attached here. The engine reports its owner's conservative capacity.
        // Prefix reuse happens on the peers (rank-local caches, agreed before
        // the first forward). With evidence the bridge mints a receipt per
        // request and advertises the frontiers both peers hold.
        // Product parity: the artifact's sampling defaults for the families
        // the product honours them for (legacy greedy defaults otherwise);
        // an omitted `max_tokens` is the pair's default (`defaultMaxTokens`).
        let samplingDefaults = EngineV2SamplingDefaults.resolve(
            modelId: modelID, modelType: modelType, modelDirectory: modelDirectory)
        var draftMiMoImageConfiguration: Data?
        if profile.id == ClusterMiMoImageCandidate.profileID {
            guard let modelDirectory else { throw DistributedEngineError.invalidConfiguration("MiMo image metadata missing") }
            let url = modelDirectory.appendingPathComponent("config.json")
            let attrs = try FileManager.default.attributesOfItem(atPath:url.path)
            guard let size = attrs[.size] as? NSNumber,size.intValue > 0,size.intValue <= 1_048_576 else {
                throw DistributedEngineError.invalidConfiguration("MiMo image configuration exceeds bound")
            }
            let bytes = try Data(contentsOf:url)
            _ = try DistributedMiMoImageIngress(configuration:bytes,expectedSHA256:expectedIdentity.configurationSHA256)
            draftMiMoImageConfiguration = bytes
        }
        var clusterGLMImageConfiguration: Data?
        if profile.id == ClusterGLMImageCandidate.profileID {
            guard modelType == "glm5_next" else { throw DistributedEngineError.invalidConfiguration("GLM image profile on another model") }
            try ClusterGLMImageCandidate.validateSource(profileID: profile.id, modelID: expectedIdentity.modelID,
                artifact: expectedIdentity.artifactSHA256, configuration: expectedIdentity.configurationSHA256)
            guard profile.id == ClusterStillImages.glmProfileID, let modelDirectory else {
                throw DistributedEngineError.invalidConfiguration("GLM image metadata missing")
            }
            let handle = try FileHandle(forReadingFrom: modelDirectory.appendingPathComponent("config.json"))
            defer { try? handle.close() }
            let bytes = try handle.read(upToCount: 32 * 1024 * 1024 + 1) ?? Data()
            _ = try DistributedGLMImageIngress(configuration: bytes, expectedSHA256: expectedIdentity.configurationSHA256)
            clusterGLMImageConfiguration = bytes
        }
        // GLM images and video on the tensor-parallel pair: bound only when both
        // ranks advertise the media contract (rank 0 holds the vision tower)
        // for the registered GLM row's text profile.
        var clusterGLMMediaIngress: DistributedGLMMediaIngress?
        if modelType == "glm5_next", owner.readiness()?.media == ClusterGLMMedia.contract,
           profile.id == ClusterGLMImageCandidate.textProfileID,
           expectedIdentity.modelID == ClusterGLMImageCandidate.runtimeModelID {
            guard let modelDirectory else { throw DistributedEngineError.invalidConfiguration("GLM media metadata missing") }
            func read(_ name: String) throws -> Data {
                let handle = try FileHandle(forReadingFrom: modelDirectory.appendingPathComponent(name))
                defer { try? handle.close() }
                return try handle.read(upToCount: 32 * 1024 * 1024 + 1) ?? Data()
            }
            clusterGLMMediaIngress = try DistributedGLMMediaIngress(configuration: read("config.json"),
                processorConfiguration: read("processor_config.json"),
                expectedSHA256: expectedIdentity.configurationSHA256,
                hostBudget: mediaHostBudget ?? DistributedMediaHostBudget.shared)
        }
        var clusterQwenMediaIngress: DistributedQwenMediaIngress?
        if owner.readiness()?.media == ClusterQwenMedia.contract {
            guard modelType == "qwen3_5", expectedIdentity.modelID == "registered_qwen38_27b",
                profile.id == "registered_qwen38_27b_greedy_generation_v1",
                let modelDirectory else {
                throw DistributedEngineError.invalidConfiguration("Qwen media readiness belongs to another model")
            }
            func boundedRead(_ name: String, optional: Bool = false) throws -> Data? {
                let url = modelDirectory.appendingPathComponent(name)
                if optional && !FileManager.default.fileExists(atPath: url.path) { return nil }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: (1 << 20) + 1) ?? Data()
                guard !bytes.isEmpty, bytes.count <= 1 << 20 else {
                    throw DistributedEngineError.invalidConfiguration("Qwen media metadata exceeds bound")
                }
                return bytes
            }
            let resolved = try Qwen3VLMediaProcessor.resolvedConfiguration(
                preprocessor: boundedRead("preprocessor_config.json", optional: true),
                processor: boundedRead("processor_config.json", optional: true))
            clusterQwenMediaIngress = try DistributedQwenMediaIngress(configuration: boundedRead("config.json")!,
                processorConfiguration: resolved, artifactSHA256: expectedIdentity.artifactSHA256,
                expectedConfigurationSHA256: expectedIdentity.configurationSHA256,
                maximumPromptTokens: profile.maxPromptTokens)
        }
        return EngineV2Bridge(
            engine: engine, modelId: modelID, tokenizer: tokenizer,
            eosTokenIds: stopTokenIDs,
            // The same client stop-string scope as the single-Mac slot: on
            // GPT-OSS, only the Harmony final message can end a request.
            stopStringScope: ModelEOSPolicy.stopStringScope(modelId: modelID, modelType: modelType),
            samplingDefaults: samplingDefaults,
            defaultMaxTokens: defaultMaxTokens(profile),
            defaultMaxTokensContextLimit: profile.served.contextTokens,
            // As many requests at once as the pair batches (its lanes); the
            // owner's own admission still bounds and refuses beyond them.
            maxConcurrentRequests: max(1, owner.concurrentRequests), residentPrefixCacheEvidence: residentPrefixEvidence,
            kvBackendKind: .contiguous, distributedFirstTokenBudgetPolicy: firstTokenBudgetPolicy,
            draftMiMoImageConfiguration:draftMiMoImageConfiguration, clusterGLMImageConfiguration:clusterGLMImageConfiguration,
            clusterGLMMediaIngress: clusterGLMMediaIngress,
            clusterQwenMediaIngress: clusterQwenMediaIngress,
            clusterQwenMediaHostBudget: clusterQwenMediaIngress == nil ? nil
                : (mediaHostBudget ?? DistributedMediaHostBudget.shared),
            // Each rank's worker holds its loaded token tables to this vocabulary.
            tokenTableRowCount: profile.vocabularySize)
    }

    /// Registry construction for a successfully started installed
    /// session. The bridge takes owner ownership exactly as makeBridge does;
    /// the registry caller supplies acquisition/release pins and retains it
    /// through shutdown. A failed factory call leaves cleanup with the caller.
    public static func makeRegistryEntry(
        owner: any DistributedResidentExecutionOwner,
        expectedIdentity: DistributedResidentIdentity,
        publicModelID: String,
        profile: DistributedResidentExecutionProfile,
        tokenizer: TokenizerHandle,
        eosTokenIDs: Set<Int>,
        modelType: String? = nil,
        firstTokenBudgetPolicy: DistributedFirstTokenBudgetPolicy? = nil,
        residentPrefixEvidence: ResidentPrefixCacheEvidence? = nil,
        modelDirectory: URL? = nil,
        pairTelemetry: DistributedPairTelemetryContext? = nil
    ) throws -> MultiModelBatchSchedulerEngine.ModelRegistryEntry {
        let bridge = try makeBridge(
            owner: owner, expectedIdentity: expectedIdentity, profile: profile,
            tokenizer: tokenizer, eosTokenIDs: eosTokenIDs,
            firstTokenBudgetPolicy: firstTokenBudgetPolicy, publicModelID: publicModelID,
            residentPrefixEvidence: residentPrefixEvidence, modelType: modelType, modelDirectory: modelDirectory,
            pairTelemetry: pairTelemetry)
        return .init(tokenizer: tokenizer, modelType: modelType, container: nil,
                     isVLM: false, engineV2Bridge: bridge, visionGate: nil)
    }

    /// The stop set a single-Mac slot of this model serves with
    /// (`EngineV2SlotFactory`): the artifact's EOS as the model loader reads
    /// it (`ModelEOSPolicy.artifactEOSTokenIds`) plus the model's EOS policy
    /// (GPT-OSS/Harmony stops at `<|call|>`, `<|return|>` and
    /// `<|endoftext|>`). The bridge adds the tokenizer's EOS, as it does for
    /// a single-Mac slot. The installed model's EOS is the base only when the
    /// directory has no model configuration.
    static func productStopTokenIDs(installed: Set<Int>, modelID: String, modelType: String?,
                                    modelDirectory: URL?, tokenizer: TokenizerHandle) -> Set<Int> {
        let base = modelDirectory.flatMap { ModelEOSPolicy.artifactEOSTokenIds(modelDirectory: $0) } ?? installed
        return ModelEOSPolicy.effectiveEOSTokenIds(modelId: modelID, modelType: modelType, base: base,
                                                   tokenToId: { tokenizer.inner.convertTokenToId($0) })
    }

    /// Same public-route bounds as saved cluster configuration. The installed
    /// session must separately verify this ID against product ModelManifest.model_id.
    /// Native CheckpointManifest has no public ID; neither a rewrite nor equality
    /// with the native runtime's model identity is implied.
    private static func validatePublicModelID(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 512,
              !value.unicodeScalars.contains(where: { $0.value < 33 || $0.value == 127 }) else {
            throw DistributedEngineError.invalidConfiguration("invalid public model identity")
        }
    }
}
