import Foundation
import MLX
@testable import MLXLMCommon
import Testing

@testable import ProviderCore

/// Track 4 complete-checkpoint durability: failed directory scans advertise
/// error/scan_failed, and ReadyV2 full-anchor publication is opt-in with the
/// parent positions-driven behavior as the default.
@Suite("Track 4 prefix cache complete checkpoint durability", .serialized)
struct Track4PrefixCacheDurabilityTests {
    private final class Publications: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [PrefixCacheReadyResult] = []

        func append(_ result: PrefixCacheReadyResult) { lock.withLock { values.append(result) } }
        var snapshot: [PrefixCacheReadyResult] { lock.withLock { values } }
    }

    @Test("a failed startup directory scan advertises error/scan_failed and no capability")
    func failedScanAdvertisesError() throws {
        let fixture = try SSDHybridCheckpointTestFixture()
        defer { fixture.remove() }
        let outside = fixture.root.appendingPathComponent(
            "outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let store = try fixture.makeStore()
        defer { store.close() }
        try FileManager.default.createSymbolicLink(
            at: fixture.modelRoot.appendingPathComponent("ff", isDirectory: true),
            withDestinationURL: outside)

        store.scanOnDisk()

        let base = PrefixCacheModelStatus(
            modelId: "fixture-model", backend: .contiguous, replayStrategy: .direct,
            state: .ready, reason: .ready)
        let advertisement = store.prefixCacheAdvertisement(base: base)
        #expect(advertisement.capability == nil)
        #expect(advertisement.status.state == .error)
        #expect(advertisement.status.reason == .scanFailed)
    }

    @Test("full-anchor ReadyV2 publication is opt-in; default keeps parent positions behavior")
    func fullReadyAnchorsAreOptIn() async throws {
        for fullAnchors in [false, true] {
            let fixture = try SSDHybridCheckpointTestFixture(paged: true, tokenCount: 1025)
            defer { fixture.remove() }
            let store = try fixture.makeStore(fullReadyAnchors: fullAnchors)
            #expect(try await fixture.donate(store, receipt: 1, position: 256) == [256])

            let staged = await store.stage(
                requestID: .init(4), request: fixture.request(),
                reserveReadScratch: fixture.reserveReadScratch, makeImportPlan: fixture.plan)
            #expect(staged.staged)
            try #require(store.takeStaged(
                requestID: .init(4), tokens: fixture.tokens, cacheSalt: "tenant-a",
                maximumSequenceLength: fixture.tokens.count + 8)).close()
            #expect(try await fixture.donate(store, receipt: 2, position: 512) == [512])

            let published = Publications()
            store.registerReadyReceipt(
                requestID: .init(3), promptTokens: fixture.tokens,
                cacheScope: "tenant-a", callback: published.append)
            store.publishReady(requestID: .init(3), positions: [])
            #expect(published.snapshot.isEmpty)

            store.publishReady(requestID: .init(3), positions: [512])
            let result = try #require(published.snapshot.last)
            #expect(result.readyAnchors.map(\.tokenCount)
                == (fullAnchors ? [256, 512] : [512]), "fullAnchors=\(fullAnchors)")

            // Repeating the publication does not duplicate or re-send the same
            // bounded set within one request.
            store.publishReady(requestID: .init(3), positions: [512])
            #expect(published.snapshot.count == 1)

            store.discardReadyReceipt(requestID: .init(3))
            await store.closeAndWait()
        }
    }

    @Test("full-anchor ReadyV2 publication caps more than 16 anchors to earliest plus deepest 15")
    func fullReadyAnchorsCapAt16() async throws {
        let fixture = try SSDHybridCheckpointTestFixture(paged: true, tokenCount: 4609)
        defer { fixture.remove() }
        let store = try fixture.makeStore(fullReadyAnchors: true)
        defer { store.close() }
        for block in 1...17 {
            let position = block * 256
            #expect(try await fixture.donate(store, receipt: UInt64(block), position: position) == [position])
        }
        let published = Publications()
        store.registerReadyReceipt(
            requestID: .init(100), promptTokens: fixture.tokens,
            cacheScope: "tenant-a", callback: published.append)
        store.publishReady(requestID: .init(100), positions: [4352])
        let result = try #require(published.snapshot.last)
        let all = (1...17).map { UInt64($0 * 256) }
        let expected = [all[0]] + Array(all.suffix(15))
        #expect(result.readyAnchors.map(\.tokenCount) == expected)
        #expect(result.readyAnchors.count == 16)
        #expect(result.readyAnchors.first?.tokenCount == 256)
        #expect(result.readyAnchors.last?.tokenCount == 4352)
        #expect(result.finalAnchor?.tokenCount == 4352)
        #expect(zip(result.readyAnchors, result.readyAnchors.dropFirst()).allSatisfy {
            $0.tokenCount < $1.tokenCount
        })
        await store.closeAndWait()
    }
}
