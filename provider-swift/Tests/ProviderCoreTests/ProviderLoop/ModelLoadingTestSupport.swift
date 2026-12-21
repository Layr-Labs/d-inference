import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Shared fixtures for the model load, unload and admission suites. They use
/// a scripted memory budget, temp folders, stub slots and no model weights.

enum ModelLoadingFixtureError: Error {
    case unexpectedEngineBuild
}

/// One temp folder per test. Model snapshots and state files live here, so a
/// test never writes under the real home folder.
struct ModelLoadingSandbox {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("model-loading-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    var daemonStateFile: URL {
        root.appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent("daemon-state.json")
    }

    var loadedModelsFile: URL {
        root.appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent("loaded-models.json")
    }

    static let stubConfig = #"{"model_type":"gpt_oss"}"#

    /// A small model folder: a config file and a few bytes of fake weights.
    func makeSnapshot(_ name: String, config: String = Self.stubConfig) throws -> URL {
        let directory = root.appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try Self.writeStubSnapshot(to: directory, config: config)
        return directory
    }

    /// Writes the stub model files into `directory`, creating it.
    static func writeStubSnapshot(to directory: URL, config: String = stubConfig) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: directory.appendingPathComponent("config.json"))
        try Data(repeating: 0x5a, count: 512)
            .write(to: directory.appendingPathComponent("model.safetensors"))
    }

    /// The weight digest of a stub snapshot with the default config, as a
    /// load reads it. A fixture that registers it for its models has loads of
    /// those snapshots pass the pre-load digest check, as on a real machine.
    static let stubSnapshotDigest: String = {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stub-snapshot-digest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard (try? writeStubSnapshot(to: directory)) != nil,
              let digest = WeightHasher.computeHash(snapshotDir: directory)
        else { preconditionFailure("could not hash a stub snapshot in \(directory.path)") }
        return digest
    }()

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// A catalog that serves manifests, or cannot be reached.
actor ManifestCatalog: SpecDecCatalogLooking {
    private let byModelID: [String: ModelManifest]
    private let forEveryModel: ModelManifest?
    private let reachable: Bool
    private let listsModels: Bool

    /// Serves `served` for every model id, and lists no model.
    init(_ served: ModelManifest?, reachable: Bool = true) {
        self.byModelID = [:]
        self.forEveryModel = served
        self.reachable = reachable
        self.listsModels = true
    }

    /// Serves each manifest for its own model id only. Model entries cannot
    /// be fetched, as from the fixtures' coordinator that is not running, so
    /// spec-dec decisions are those of a loop without this catalog.
    init(manifests: [ModelManifest]) {
        self.byModelID = Dictionary(manifests.map { ($0.modelID, $0) }, uniquingKeysWith: { first, _ in first })
        self.forEveryModel = nil
        self.reachable = true
        self.listsModels = false
    }

    func model(id: String) async throws -> CatalogModel? {
        guard listsModels else { throw ModelCatalogError.unreachable("no route") }
        return nil
    }

    func manifest(id: String, aggregateSHA256: String) async throws -> ModelManifest? {
        guard reachable else { throw ModelCatalogError.unreachable("no route") }
        return byModelID[id] ?? forEveryModel
    }
}

enum ModelLoadingFixtures {
    /// Gives `loop` a catalog that publishes each model's manifest as its
    /// snapshot is now, so a verified load reports its digest. A model with an
    /// accepted digest does not load without its manifest.
    static func publishCatalogManifests(_ snapshots: [String: URL], on loop: ProviderLoop) async throws {
        let manifests = try snapshots.map { try catalogManifest(modelID: $0.key, snapshot: $0.value) }
        await loop.setSpecDecFunnelForTesting(
            SpecDecArtifactFunnel(resolver: SpecDecResolver(), catalog: ManifestCatalog(manifests: manifests)))
    }

    /// The catalog manifest of `snapshot` as published: every verified file by
    /// its path below the snapshot, or under the name `renamed` gives it.
    static func catalogManifest(
        modelID: String, snapshot: URL, renamed: [String: String] = [:]
    ) throws -> ModelManifest {
        let files = try #require(VerifiedWeightFiles.read(snapshotDir: snapshot))
        let listed = files.entries.sorted { $0.key < $1.key }.map { name, entry in
            ManifestFile(
                path: renamed[name] ?? name, sizeBytes: Int64(entry.byteCount), sha256: entry.sha256,
                role: ModelScanner.roleFor(filename: name))
        }
        return ModelManifest(
            schemaVersion: 1, modelID: modelID, version: "1", r2Prefix: "fixture",
            aggregateSHA256: files.digest, totalSizeBytes: listed.reduce(0) { $0 + $1.sizeBytes },
            fileCount: listed.count, files: listed, createdAt: Date(timeIntervalSince1970: 0))
    }

    static func model(
        _ id: String, memoryGb: Double = 0.01, modelType: String = "gpt_oss",
        weightHash: String? = nil
    ) -> ModelInfo {
        ModelInfo(
            id: id, modelType: modelType, sizeBytes: 1 << 20,
            estimatedMemoryGb: memoryGb, weightHash: weightHash)
    }

    static let defaultHardware = HardwareInfo(
        machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4,
        chipTier: .max,
        memoryGb: 64, memoryAvailableGb: 60,
        cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
        gpuCores: 40, memoryBandwidthGbs: 546)

    /// A loop on a scripted machine (no host memory reads for the budget),
    /// with MTP off, an isolated engine runtime and a temp daemon state file.
    static func makeLoop(
        sandbox: ModelLoadingSandbox,
        models: [ModelInfo] = [],
        maxModelSlots: UInt64 = 3,
        physicalBytes: UInt64 = 64 << 30,
        modelHashes: [String: String] = [:],
        beforeModelLoad: (@Sendable (String) async -> Void)? = nil,
        hardware: HardwareInfo = ModelLoadingFixtures.defaultHardware,
        runtimeCapabilities: Set<ProviderRuntimeCapability> = [],
        mtpMode: MTPMode = .off,
        localEndpoint: LocalInferenceHTTPConfig? = nil,
        local: LocalSettings? = nil,
        attestationSigner: (any AttestationSigner)? = nil
    ) async throws -> ProviderLoop {
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/ignored",
            hardware: hardware,
            models: models,
            config: ProviderConfig(
                provider: ProviderSettings(name: "model-loading-test", memoryReserveGB: 0),
                backend: BackendSettings(
                    idleTimeoutMins: 0, maxModelSlots: maxModelSlots, mtpMode: mtpMode),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60),
                local: local
            ),
            runtimeCapabilities: runtimeCapabilities,
            modelHashes: modelHashes,
            localEndpoint: localEndpoint
        )
        let loop = try ProviderLoop(
            config: config,
            attestationSigner: attestationSigner,
            beforeModelLoad: beforeModelLoad,
            kvBudgetForTesting: ScriptedProviderMemory.budget(
                physicalBytes: physicalBytes, modelIDs: models.map(\.id)))
        await loop.setDaemonStateFileForTesting(sandbox.daemonStateFile)
        await loop.setEngineV2RuntimeForTesting(EngineV2Runtime())
        return loop
    }

    /// Pin the load-admission memory sample to a fixed value.
    static func setAvailableMemory(_ loop: ProviderLoop, gb: Double) async {
        await loop.setEngineV2SlotHooksForTesting(.init(
            availableMemoryGb: gb,
            makeEngine: { _, _ in throw ModelLoadingFixtureError.unexpectedEngineBuild }))
    }

    /// Rewrite `file` with other bytes of the same length and put its
    /// modification time back, so its name, size and time all match what they
    /// were. The time is first pinned to a whole second, which the file system
    /// restores exactly.
    static func rewriteKeepingSizeAndTime(_ file: URL, with bytes: Data) throws {
        let fileManager = FileManager.default
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        let before = try fileManager.attributesOfItem(atPath: file.path)
        let size = try #require(before[.size] as? UInt64)
        #expect(before[.modificationDate] as? Date == modified)
        #expect(UInt64(bytes.count) == size)
        try bytes.write(to: file)
        try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        let after = try fileManager.attributesOfItem(atPath: file.path)
        #expect(after[.size] as? UInt64 == size)
        #expect(after[.modificationDate] as? Date == modified)
    }
}

/// Records the model id the before-load hook sees, then starts shutdown.
actor ModelLoadHookRecorder {
    private(set) var seen: [String] = []
    private var loop: ProviderLoop?

    func attach(_ loop: ProviderLoop) {
        self.loop = loop
    }

    func recordAndShutDown(_ modelId: String) async {
        seen.append(modelId)
        await loop?.beginShutdownForTesting()
    }
}

struct ModelLoadingWarmState: Sendable, Equatable {
    let warmModels: [String]
    let currentModel: String?
    let currentModelHash: String?
}

/// Poll a condition for up to about 10 seconds.
func modelLoadingWaitUntil(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

extension ProviderLoop {
    func modelLoadingInstallSlot(
        _ modelId: String,
        bridge: EngineV2Bridge,
        weightsBytes: Int = 0,
        modelType: String? = "gpt_oss",
        lastInferenceAt: ContinuousClock.Instant = .now,
        tokenizer: TokenizerHandle = TokenizerHandle(StubBridgeTokenizer()),
        verifiedDigest: String? = nil
    ) {
        modelSlots[modelId] = ModelSlot(
            engineV2: bridge,
            container: mtpFloorContainer(),
            tokenizer: tokenizer,
            sizing: SlotSizingSnapshot(
                weightsBytes: weightsBytes, fp16KVBytesPerToken: 20_480,
                maxContextLength: 8192, defaultMaxTokens: 4096),
            modelArtifactSHA256: verifiedDigest,
            isVLM: false,
            modelType: modelType,
            lastInferenceAt: lastInferenceAt)
    }

    func modelLoadingResidentIDs() -> [String] { modelSlots.keys.sorted() }

    func modelLoadingSetLoadingAny(_ value: Bool) { isLoadingAny = value }

    func modelLoadingIsLoadingAny() -> Bool { isLoadingAny }

    func modelLoadingLoadGateWaiterCount() -> Int { loadGateWaiters.count }

    func modelLoadingMarkLoading(_ modelId: String) { modelsLoading.insert(modelId) }

    func modelLoadingClearLoading(_ modelId: String) { modelsLoading.remove(modelId) }

    func modelLoadingInFlightIDs() -> Set<String> { modelsLoading }

    func modelLoadingLoadingWaiterCount(_ modelId: String) -> Int {
        loadingWaiters[modelId]?.count ?? 0
    }

    /// Resume parked same-model waiters. A non-nil message resumes them with
    /// `InferenceError.modelLoadFailed(message)`, as a failed first load does.
    func modelLoadingResumeLoadingWaiters(_ modelId: String, failure message: String? = nil) {
        for waiter in loadingWaiters.removeValue(forKey: modelId) ?? [] {
            if let message {
                waiter.resume(throwing: InferenceError.modelLoadFailed(message))
            } else {
                waiter.resume()
            }
        }
    }

    func modelLoadingMarkUnloading(_ modelId: String) { modelsUnloading.insert(modelId) }

    func modelLoadingUnloadWaiterCount(_ modelId: String) -> Int {
        unloadingWaiters[modelId]?.count ?? 0
    }

    func modelLoadingFinishUnloading(_ modelId: String) {
        modelsUnloading.remove(modelId)
        for waiter in unloadingWaiters.removeValue(forKey: modelId) ?? [] {
            waiter.resume()
        }
    }

    func modelLoadingSetRequest(_ requestID: String, model: String?) {
        requestToModel[requestID] = model
    }

    func modelLoadingLastLoadError() -> DaemonState.ModelLoadError? { lastModelLoadError }

    func modelLoadingSetLiveHash(_ modelId: String, _ hash: String?) {
        liveModelHashes[modelId] = hash
    }

    func modelLoadingFingerprint(_ modelId: String) -> String? { modelHashFingerprints[modelId] }

    func modelLoadingAdvertise(_ info: ModelInfo) { advertisedModels[info.id] = info }

    func modelLoadingMarkFailedSelfTest(_ modelId: String, hash: String) {
        failedSelfTestHashes[modelId] = hash
    }

    func modelLoadingHasQwen4RetirementWindow() -> Bool { qwen4MemoryRetirement != nil }

    func modelLoadingReserveEpoch() -> UInt64 { activationReserveEpoch }

    func modelLoadingWarmState() -> ModelLoadingWarmState {
        ModelLoadingWarmState(
            warmModels: state.warmModels,
            currentModel: state.currentModel,
            currentModelHash: state.currentModelHash)
    }
}
