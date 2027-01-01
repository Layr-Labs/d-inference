import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
@testable import ProviderCore

final class SSDHybridCheckpointTestFixture: @unchecked Sendable {
    let root: URL
    let modelRoot: URL
    let key = SymmetricKey(size: .bits256)
    let identity: CBv2CompleteCheckpointIdentity
    var tokens: [Int]
    let codec: CBv2CompleteCheckpointCodec
    let budget: GlobalKVCacheBudget
    let backend: PagedKVBackend?
    let sharedPaged: Bool
    var backendLayout: String {
        backend != nil ? CBv2CompleteCheckpointManifest.pagedLayout : CBv2CompleteCheckpointManifest.layout
    }

    init(sharedPaged: Bool = false, paged: Bool = false, budget: GlobalKVCacheBudget? = nil,
         tokenCount: Int = 513, identity: CBv2CompleteCheckpointIdentity? = nil) throws {
        self.identity = identity ?? CBv2CompleteCheckpointIdentity(
            modelAggregateHash: "fixture-weights", promptContractID: "fixture-template",
            buildID: "fixture-build", numericsFingerprint: "fixture-numerics")
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        tokens = (0..<tokenCount).map { $0 % 31 }
        self.sharedPaged = sharedPaged
        let usesPaged = sharedPaged || paged
        self.budget = budget ?? GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0, memorySnapshot: {
            let usage = Memory.snapshot()
            return .init(total: 64 << 30, active: UInt64(usage.activeMemory),
                         cache: UInt64(usage.cacheMemory), systemAvailable: 64 << 30)
        })
        root = try SSDTestDirectory.parent().appendingPathComponent("complete-store-\(UUID().uuidString)")
        modelRoot = root.appendingPathComponent("0123456789ab")
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)
        let kinds = [CBv2LayerKind(attention: .full, headDim: usesPaged ? 64 : 2,
                                  kvHeads: 1, queryHeads: 1, modelLayerIndex: 0)]
        let spec = CBv2RecurrentStateSpec(layers: [.init(
            modelLayerIndex: 1, convShape: [1, 2, 2], convDType: .float32,
            ssmShape: [1, 2, 2, 2], ssmDType: .float32)])
        let pagedConfig = usesPaged ? PagedKVPoolConfig(
            capacityBytes: 128 << 20, dtype: .float32, maxPrefillChunk: 256,
            segmentSizeBytes: 64 << 10, layerDTypes: [.float32]) : nil
        let residency: any CBv2KVResidencyPolicy
        if let pagedConfig { residency = CBv2PagedKVResidency(config: pagedConfig) }
        else { residency = CBv2ContiguousKVResidency() }
        let admission = AdmissionV2(
            layerKinds: kinds, bytesCapacity: 128 << 20,
            config: .init(watermarkFraction: 0, elementBytes: 4,
                          fixedBytesPerRequest: try spec.fixedBytesPerRequest()),
            residency: residency,
            processMemoryOwner: sharedPaged ? self.budget.makeEngineMemoryOwner() : nil)
        if let pagedConfig {
            let backend = try PagedKVBackend(layerKinds: kinds, config: pagedConfig)
            backend.pool.bindAdmission(admission)
            self.backend = backend
        } else {
            backend = nil
        }
        codec = CBv2CompleteCheckpointCodec(identity: self.identity, layerKinds: kinds,
            recurrentSpec: spec,
            kvDTypes: [.float32], assistant: nil,
            admission: admission, pagedConfig: pagedConfig)
    }

    func makeStore(readCap: Int = 16 << 20, epoch: Bool = true, useGlobalBudget: Bool = true, diskBudget: SSDDiskBudget = SSDDiskBudget(),
                   losslessCompression: Bool = false,
                   maxWriteBytesPerDay: Int = 1 << 30,
                   writeBudget: SSDWriteBudget? = nil,
                   sharedWriteBudgetAccount: SSDWriteRootBudget? = nil,
                   diskBudgetBytes: @escaping @Sendable () -> Int = { 1 << 30 },
                   donationRecorder: any PrefixCacheDonationRecording = PrefixCacheDonationTelemetry.shared,
                   utilityRetentionEnabled: Bool = false, keyFingerprint: String = "fixture-key", incrementalCheckpoints: Bool = false,
                   parallelStage: Bool = true, fastPlanes: Bool = false, ttlMode: SSDPrefixCachePolicy.TTLMode = .sliding,
                   memoryOnlyTier: MemoryOnlyCheckpointTier? = nil,
                   duplicateIdentityCache: Bool = false,
                   terminalGeneratedCheckpoint: Bool = false,
                   identity overrideIdentity: CBv2CompleteCheckpointIdentity? = nil,
                   exactBudgetAdmission: Bool = false,
                   fullReadyAnchors: Bool = false,
                   fastCheckpointCodec: Bool = false,
                   coveredWritesOnly: Bool = false,
                          heldFiles: SSDHeldFiles? = nil,
                   writeNowSeconds: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
                   maintainWholeRoot: @escaping @Sendable () -> Void = {}) throws -> SSDHybridCheckpointStore {
        let storeIdentity = overrideIdentity ?? identity
        let epochStore: SSDCacheEpochStore? = epoch ? try .init(root: modelRoot, binding: .init(
            modelId: "fixture-model", modelAggregateHash: storeIdentity.modelAggregateHash,
            promptContractId: storeIdentity.promptContractID, blockHashVersion: CBv2BlockHasher.version,
            blockSize: PrefixCachePolicy.blockSize, layoutEpoch: SSDHybridCheckpointEnvelope.layoutEpoch(
                identity: storeIdentity, backendLayout: backendLayout),
            keyFingerprint: keyFingerprint)) : nil
        let store = SSDHybridCheckpointStore(config: .init(modelId: "fixture-model", identity: storeIdentity,
            backendLayout: backendLayout,
            losslessCompression: losslessCompression,
            root: modelRoot, dedicatedRoot: root, epochStore: epochStore, maxReadBytes: readCap,
            maxStageMillis: 1000, minEffectiveTokens: 256, ttlSeconds: 3600, ttlMode: ttlMode, strictFsync: false,
            nowSeconds: { Int64(Date().timeIntervalSince1970) }, diskBudgetBytes: diskBudgetBytes, maintainWholeRoot: maintainWholeRoot,
            incrementalCheckpoints: incrementalCheckpoints, parallelStage: parallelStage, fastPlanes: fastPlanes,
            fastCheckpointCodec: fastCheckpointCodec,
            memoryOnlyTier: memoryOnlyTier, duplicateIdentityCache: duplicateIdentityCache,
            terminalGeneratedCheckpoint: terminalGeneratedCheckpoint,
            exactBudgetAdmission: exactBudgetAdmission, fullReadyAnchors: fullReadyAnchors,
            utilityRetentionEnabled: utilityRetentionEnabled, coveredWritesOnly: coveredWritesOnly,
            heldFiles: heldFiles),
            kekKey: key, kvBudget: useGlobalBudget ? budget : nil, diskBudget: diskBudget,
            maxWriteBytesPerDay: maxWriteBytesPerDay, writeBudget: writeBudget,
            sharedWriteBudgetAccount: sharedWriteBudgetAccount, donationRecorder: donationRecorder, writeNowSeconds: writeNowSeconds)
        store.scanOnDisk()
        return store
    }

    func manifest(position: Int = 256, scope: String = "tenant-a", chunkSize: Int = 256) throws -> CBv2CompleteCheckpointManifest {
        .init(identity: identity, position: position, chunkSize: chunkSize, prefixTokens: Array(tokens.prefix(position)),
              cacheSalt: scope, assistantCodecID: nil, tensors: try codec.tensorDescriptors(position: position),
              backendLayout: backendLayout)
    }

    func source(position: Int = 256, scope: String = "tenant-a", chunkSize: Int = 256) throws -> CBv2CompleteCheckpointExport {
        let manifest = try manifest(position: position, scope: scope, chunkSize: chunkSize)
        let arrays = manifest.tensors.enumerated().map { index, tensor in
            MLXArray(Array(repeating: Float(index + 1), count: tensor.byteCount / 4)).reshaped(tensor.shape)
        }
        eval(arrays)
        return .init(manifest: manifest, arrays: arrays, usesProcessMemoryOwner: sharedPaged)
    }

    func request(scope: String = "tenant-a") -> CBv2Request {
        var request = CBv2Request(id: .init(7), promptTokens: tokens, maxTokens: 8)
        request.cacheSalt = scope
        return request
    }

    func reserveReadScratch() throws -> CBv2CompleteCheckpointIOLease {
        if sharedPaged { return .init(reservation: .init(onRelease: {}), usesProcessMemoryOwner: true) }
        return .init(reservation: try codec.admission.reserveTransient(
            bytes: CBv2CompleteCheckpointManifest.maximumProviderScratchBytes))
    }

    func plan(_ manifest: CBv2CompleteCheckpointManifest) throws -> CBv2CompleteCheckpointImportPlan {
        try codec.plan(manifest: manifest, request: request())
    }

    func donate(_ store: SSDHybridCheckpointStore, receipt: UInt64 = 10, position: Int = 256,
                chunkSize: Int = 256) async throws -> [Int] {
        try await donate(store, source(position: position, chunkSize: chunkSize), receipt: receipt)
    }

    /// Donates `source` for the fixture's prompt and returns the settled positions.
    func donate(_ store: SSDHybridCheckpointStore, _ source: CBv2CompleteCheckpointExport,
                receipt: UInt64 = 10) async -> [Int] {
        await withCheckedContinuation { continuation in
            store.donate(source, requestID: .init(receipt), tokens: tokens, cacheSalt: "tenant-a") { continuation.resume(returning: $0) }
        }
    }

    /// Starts a donation without awaiting its settlement, so later donations
    /// can queue behind a blocked writer. `onSettled` runs inside the store's
    /// completion callback, which for an admitted job runs on the writer.
    func startDonation(_ store: SSDHybridCheckpointStore, receipt: UInt64 = 10, position: Int = 256,
                       scope: String = "tenant-a",
                       onSettled: @escaping @Sendable () -> Void = {}) throws -> Task<[Int], Never> {
        let source = try source(position: position, scope: scope)
        let tokens = self.tokens
        return Task {
            await withCheckedContinuation { continuation in
                store.donate(source, requestID: .init(receipt), tokens: tokens, cacheSalt: scope) {
                    onSettled()
                    continuation.resume(returning: $0)
                }
            }
        }
    }

    func file(_ store: SSDHybridCheckpointStore, position: Int = 256) -> URL {
        let chain = store.hashes(tokens: tokens, scope: "tenant-a")
        let tag = store.lookupKeys.checkpointTag(chainHash: chain[position / 256 - 1], cacheSalt: "tenant-a")
        return SSDBlockStore.fileURL(root: modelRoot, tag16Hex: Data(tag.prefix(16)).hexString)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
