import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

@Suite("Complete checkpoint duplicate validation", .serialized)
struct SSDHybridCheckpointDuplicateTests {
    @Test("different valid prefill geometries preserve the original checkpoint and epoch",
          arguments: [false, true], [512, 2048])
    func differentChunkSizes(paged: Bool, storedChunkSize: Int) async throws {
        let fixture = try SSDHybridCheckpointTestFixture(paged: paged, tokenCount: 4097)
        defer { fixture.remove() }
        let store = try fixture.makeStore()
        let position = 2048
        let incomingChunkSize = storedChunkSize == 512 ? 2048 : 512
        #expect(try await fixture.donate(store, position: position, chunkSize: storedChunkSize) == [position])
        let file = fixture.file(store, position: position)
        let before = try Data(contentsOf: file)
        let epoch = store.config.epochStore?.current

        // Neither submission has staged the file: the second donation must
        // authenticate the first execution's complete checkpoint from disk.
        #expect(try await fixture.donate(store, receipt: 11, position: position,
                                        chunkSize: incomingChunkSize) == [position])
        #expect(try Data(contentsOf: file) == before)
        #expect(store.config.epochStore?.current == epoch)
        #expect(store.stats().entries == 1)
        #expect(store.stats().filesWritten == 1)
        #expect(store.stats().filesRead == 1)
        #expect(store.stats().donationReadBytes > 0)
        #expect(store.stats().corruptDropped == 0)

        let request = fixture.request()
        let staged = await store.stage(requestID: .init(12), request: request,
                                       reserveReadScratch: fixture.reserveReadScratch) { manifest in
            try fixture.codec.plan(manifest: manifest, request: request)
        }
        #expect(staged.staged)
        let checkpoint = try #require(store.takeStaged(
            requestID: .init(12), tokens: fixture.tokens, cacheSalt: "tenant-a",
            maximumSequenceLength: fixture.tokens.count + request.maxTokens))
        #expect(checkpoint.manifest.chunkSize == storedChunkSize)
        #expect(checkpoint.manifest.position == position)
        checkpoint.close()
        await store.closeAndWait()
        #expect(store.stats().stagedBytesInUse == 0)
        #expect(await fixture.budget.outstandingReservedBytes() == 0)
    }

    @Test("opted-in duplicate identity cache reuses a validated durable identity until the file changes")
    func validatedDuplicateIdentityCache() async throws {
        try await Device.withDefaultDevice(.cpu) {
            let fixture = try SSDHybridCheckpointTestFixture(tokenCount: 4097)
            defer { fixture.remove() }
            let store = try fixture.makeStore(duplicateIdentityCache: true)
            defer { store.close() }
            let position = 2048
            #expect(try await fixture.donate(store, position: position, chunkSize: 512) == [position])
            let file = fixture.file(store, position: position)

            // The first un-staged duplicate authenticates the stored execution.
            #expect(try await fixture.donate(store, receipt: 31, position: position, chunkSize: 2048) == [position])
            #expect(store.stats().filesRead == 1)
            let validatedReadBytes = store.stats().donationReadBytes
            #expect(validatedReadBytes > 0)

            // The next duplicate reuses the recorded metadata-only identity proof.
            #expect(try await fixture.donate(store, receipt: 32, position: position, chunkSize: 512) == [position])
            #expect(store.stats().filesRead == 1)
            #expect(store.stats().donationReadBytes == validatedReadBytes)
            #expect(store.stats().filesWritten == 1)
            #expect(store.stats().entries == 1)

            // Replacing the file changes its identity; validation runs again and
            // rejects the corrupt copy instead of trusting the cached proof.
            var corrupt = try Data(contentsOf: file)
            corrupt[corrupt.count - 1] ^= 1
            try corrupt.write(to: file, options: .atomic)
            #expect(try await fixture.donate(store, receipt: 33, position: position, chunkSize: 512).isEmpty)
            #expect(store.stats().filesRead == 2)
            #expect(store.stats().corruptDropped == 1)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            await store.closeAndWait()
            #expect(store.stats().stagedBytesInUse == 0)
            #expect(await fixture.budget.outstandingReservedBytes() == 0)
        }
    }

    @Test("default duplicate identity cache stays off and reauthenticates every un-staged duplicate")
    func duplicateIdentityCacheDefaultsOff() async throws {
        try await Device.withDefaultDevice(.cpu) {
            let fixture = try SSDHybridCheckpointTestFixture(tokenCount: 4097)
            defer { fixture.remove() }
            let store = try fixture.makeStore()
            defer { store.close() }
            let position = 2048
            #expect(try await fixture.donate(store, position: position, chunkSize: 512) == [position])
            #expect(try await fixture.donate(store, receipt: 41, position: position, chunkSize: 2048) == [position])
            #expect(store.stats().filesRead == 1)
            let firstReadBytes = store.stats().donationReadBytes
            #expect(firstReadBytes > 0)
            #expect(try await fixture.donate(store, receipt: 42, position: position, chunkSize: 512) == [position])
            #expect(store.stats().filesRead == 2)
            #expect(store.stats().donationReadBytes > firstReadBytes)
            #expect(store.stats().entries == 1)
            await store.closeAndWait()
            #expect(await fixture.budget.outstandingReservedBytes() == 0)
        }
    }

    enum InvalidStoredCheckpoint: String, CaseIterable, Sendable {
        case wrongScope, wrongPrefix, wrongRuntimeIdentity, wrongAssistantCodec
        case missingRecurrentState, wrongBoundary, missingFinalSegment
        case lateCorruption, truncatedPayload, trailingBytes
    }

    @Test("different geometry does not excuse invalid identity, missing state, or incomplete authentication",
          arguments: InvalidStoredCheckpoint.allCases)
    func invalidStoredCheckpoint(_ fault: InvalidStoredCheckpoint) async throws {
        let fixture = try SSDHybridCheckpointTestFixture(tokenCount: 4097)
        defer { fixture.remove() }
        let store = try fixture.makeStore()
        let position = 2048
        #expect(try await fixture.donate(store, position: position, chunkSize: 512) == [position])
        let file = fixture.file(store, position: position)
        let epoch = store.config.epochStore?.current
        try replaceStoredCheckpoint(fault, fixture: fixture, store: store, position: position)

        #expect(try await fixture.donate(store, receipt: 21, position: position, chunkSize: 2048).isEmpty)
        // Removing one unreadable file keeps the model epoch.
        #expect(store.config.epochStore?.current == epoch)
        #expect(store.stats().filesWritten == 1)
        #expect(store.stats().entries == 0)
        #expect(store.stats().corruptDropped == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await store.closeAndWait()
        #expect(store.stats().stagedBytesInUse == 0)
        #expect(await fixture.budget.outstandingReservedBytes() == 0)
    }

    private func replaceStoredCheckpoint(
        _ fault: InvalidStoredCheckpoint, fixture: SSDHybridCheckpointTestFixture,
        store: SSDHybridCheckpointStore, position: Int
    ) throws {
        let file = fixture.file(store, position: position)
        switch fault {
        case .lateCorruption, .truncatedPayload, .trailingBytes:
            var bytes = try Data(contentsOf: file)
            switch fault {
            case .lateCorruption: bytes[bytes.count - 1] ^= 1
            case .truncatedPayload: bytes.removeLast()
            case .trailingBytes: bytes.append(0)
            default: break
            }
            try bytes.write(to: file, options: .atomic)
        default:
            let storedPosition = fault == .wrongBoundary ? 1024 : position
            let original = try fixture.manifest(position: storedPosition, chunkSize: 512)
            var tokens = original.prefixTokens
            if fault == .wrongPrefix { tokens[0] += 1 }
            let identity = fault == .wrongRuntimeIdentity
                ? CBv2CompleteCheckpointIdentity(
                    modelAggregateHash: fixture.identity.modelAggregateHash,
                    promptContractID: fixture.identity.promptContractID,
                    buildID: fixture.identity.buildID, numericsFingerprint: "another-runtime")
                : fixture.identity
            let manifest = CBv2CompleteCheckpointManifest(
                identity: identity, position: storedPosition, chunkSize: original.chunkSize,
                prefixTokens: tokens, cacheSalt: fault == .wrongScope ? "tenant-b" : original.cacheSalt,
                assistantCodecID: fault == .wrongAssistantCodec ? "another-assistant" : nil,
                tensors: fault == .missingRecurrentState ? Array(original.tensors.dropLast()) : original.tensors,
                backendLayout: original.backendLayout)
            let envelope = try SSDHybridCheckpointEnvelope(
                manifest: manifest, lookupKeys: store.lookupKeys, maximumPlaintextBytes: 16 << 20)
            let chain = store.hashes(tokens: fixture.tokens, scope: "tenant-a")
            let tag = store.lookupKeys.checkpointTag(chainHash: chain[position / 256 - 1], cacheSalt: "tenant-a")
            let metadata = envelope.metadata(tag: tag, identity: fixture.identity,
                                             createdAt: store.config.nowSeconds(), backendLayout: fixture.backendLayout)
            let header: SSDBlockMetadata
            if fault == .missingFinalSegment {
                // Every declared chunk is authenticated, but the manifest's
                // final tensor segment is absent from the public envelope.
                header = SSDBlockMetadata(
                    lookupTag: metadata.lookupTag, weightHash: metadata.weightHash,
                    layoutEpoch: metadata.layoutEpoch, blockSize: metadata.blockSize,
                    layerCount: metadata.layerCount, chunks: Array(metadata.chunks.dropLast()),
                    chunkPlaintextSizes: Array(metadata.chunkPlaintextSizes.dropLast()),
                    createdAt: metadata.createdAt)
            } else {
                header = metadata
            }
            _ = try SSDBlockStore.writeStreaming(
                to: file, metadata: header, kekKey: fixture.key,
                maximumChunkBytes: CBv2CompleteCheckpointManifest.maximumSegmentBytes
            ) { index in
                index == 0 ? envelope.manifestBytes : Data(count: envelope.segments[index - 1].bytes)
            }
        }
    }
}
