import CryptoKit
import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

@Suite("Historical SSD checkpoint profile isolation", .serialized)
struct HistoricalCheckpointNamespaceTests {
    private let layout = CBv2CompleteCheckpointManifest.historicalAttentionLayout

    @Test("Only a fixed native historical grid needs a distinct namespace")
    func fixedGridIdentity() {
        var config = CBv2SchedulerConfig(maxConcurrentRequests: 1, maxBatchedTokensPerStep: 2048,
                                        prefillChunkSize: 1536)
        func fields(_ requiresGrid: Bool = true, _ hasDrafter: Bool = false,
                    _ storage: String? = nil) -> [String: String] {
            EngineV2SlotFactory.historicalCheckpointGridIdentity(requiresGrid: requiresGrid,
                layout: storage ?? layout, hasDrafter: hasDrafter, scheduler: config)
        }
        config.soloPrefillStripeTokens = nil
        #expect(fields() == ["historical.fixedTextGrid": "1536"])
        #expect(fields(false).isEmpty)
        #expect(fields(true, true).isEmpty)
        #expect(fields(true, false, CBv2CompleteCheckpointManifest.quantizedHistoricalLayout).isEmpty)
        config.prefillChunkSize = 4096
        #expect(fields() == ["historical.fixedTextGrid": "2048"])
        config.soloPrefillStripeTokens = 8192
        #expect(fields().isEmpty)
        config.soloPrefillStripeTokens = nil
        config.maxConcurrentRequests = 2
        #expect(fields().isEmpty)
    }

    @Test("Each profile can donate and restore the same boundary after reopening the store",
          arguments: [false, true])
    func reopenMixedWriters(fixedFirst: Bool) async throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let root = try SSDTestDirectory.parent().appendingPathComponent("profile-\(UUID())")
        defer {
            SSDWholeRootMaintainer.shared.stopPeriodicMaintenance(root: root)
            try? FileManager.default.removeItem(at: root)
        }
        let key = SymmetricKey(size: .bits256)
        let env = ["DARKBLOOM_PREFIX_CACHE_ALLOW_EPHEMERAL": "1",
                   "DARKBLOOM_PREFIX_CACHE_TEST_ROOT": root.path,
                   "DARKBLOOM_PREFIX_CACHE_TEST_PERSISTENT_KEY": "1"]
        let position = 1024
        let tokens = (0...position).map { $0 % 31 }
        let request = CBv2Request(id: .init(11), promptTokens: tokens, maxTokens: 8, cacheSalt: "scope")
        let kinds = [
            CBv2LayerKind(attention: .full, headDim: 64, kvHeads: 1, queryHeads: 2),
            CBv2LayerKind(attention: .slidingWindow(17), headDim: 64, kvHeads: 1, queryHeads: 2),
        ]
        let pool = PagedKVPoolConfig(capacityBytes: 64 << 20, maxPrefillChunk: position,
                                     segmentSizeBytes: 64 << 10, layerDTypes: [.float16, .float16])
        let hash = String(repeating: "a", count: 64)
        func codec(fixed: Bool) throws -> CBv2CompleteCheckpointCodec {
            var config = CBv2SchedulerConfig(maxConcurrentRequests: fixed ? 1 : 2,
                maxBatchedTokensPerStep: position, prefillChunkSize: position)
            config.soloPrefillStripeTokens = nil
            let fields = EngineV2SlotFactory.historicalCheckpointGridIdentity(requiresGrid: true,
                layout: layout, hasDrafter: false, scheduler: config)
            let identity = try #require(PrefixCachePolicy.completeCheckpointIdentity(
                modelAggregateHash: hash, promptContractID: hash, binaryHash: hash, loadedMetallibHash: hash,
                osVersion: "fixture", mtpConfig: .init(), assistantCodecID: nil, environment: [:],
                processEnvironment: [:], additionalNumerics: fields))
            let admission = AdmissionV2(layerKinds: kinds, bytesCapacity: pool.capacityBytes,
                config: .init(watermarkFraction: 0, elementBytes: 2), residency: CBv2PagedKVResidency(config: pool))
            return CBv2CompleteCheckpointCodec(identity: identity, layerKinds: kinds, recurrentSpec: nil,
                kvDTypes: [.float16, .float16], assistant: nil, admission: admission, pagedConfig: pool,
                historicalPrefillPolicy: fixed ? .widthOneText(config) : .ordinary)
        }
        func open(_ codec: CBv2CompleteCheckpointCodec) async throws -> SSDHybridCheckpointStore {
            try await SSDHybridCheckpointStoreFactory.build(modelId: "fixture", identity: codec.identity,
                backendLayout: layout, kvBudget: nil, environment: env, persistentKeyLoader: { _ in key }).get()
        }
        for fixed in [fixedFirst, !fixedFirst] {
            let writer = try codec(fixed: fixed)
            let store = try await open(writer)
            var manifest = CBv2CompleteCheckpointManifest(identity: writer.identity, position: position,
                chunkSize: position, prefixTokens: Array(tokens.prefix(position)), cacheSalt: request.cacheSalt,
                assistantCodecID: nil, tensors: try writer.tensorDescriptors(position: position),
                backendLayout: layout, attentionLayers: try #require(writer.historicalLayout).layers)
            manifest.historicalPrefillGrid = writer.historicalPrefillGrid
            let source = CBv2CompleteCheckpointExport(manifest: manifest, arrays:
                manifest.tensors.map { MLXArray.zeros($0.shape, dtype: .float16) })
            let settled = await withCheckedContinuation { continuation in
                store.donate(source, requestID: .init(1), tokens: tokens, cacheSalt: request.cacheSalt) {
                    continuation.resume(returning: $0)
                }
            }
            #expect(settled == [position])
            #expect(store.stats().filesWritten == 1)
            await store.closeAndWait()
        }
        for fixed in [fixedFirst, !fixedFirst] {
            let reader = try codec(fixed: fixed)
            let store = try await open(reader)
            let staged = await store.stage(requestID: request.id, request: request, reserveReadScratch: {
                .init(reservation: try reader.admission.reserveTransient(
                    bytes: CBv2CompleteCheckpointManifest.maximumProviderScratchBytes))
            }, makeImportPlan: { try reader.plan(manifest: $0, request: request) })
            #expect(staged.staged)
            let checkpoint = store.takeStaged(requestID: request.id, tokens: tokens,
                cacheSalt: request.cacheSalt, maximumSequenceLength: tokens.count + request.maxTokens)
            #expect(checkpoint?.manifest.position == position)
            #expect(checkpoint?.manifest.historicalPrefillGrid == reader.historicalPrefillGrid)
            checkpoint?.close()
            #expect(store.stats().filesRead > 0)
            #expect(store.stats().corruptDropped == 0)
            await store.closeAndWait()
        }
    }
}
