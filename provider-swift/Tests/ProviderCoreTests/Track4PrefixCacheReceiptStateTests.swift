import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Track 4 coordinator-facing receipt/epoch/advert state sync. Pure CPU-only
/// checks against the production sequencer and `ProviderState` advertisement.
@Suite("Track 4 prefix cache receipt sequencing and advert sync")
struct Track4PrefixCacheReceiptStateTests {
    private final class Messages: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [OutboundMessage] = []

        func append(_ message: OutboundMessage) { lock.withLock { values.append(message) } }
        var snapshot: [OutboundMessage] { lock.withLock { values } }
    }

    private final class EpochSource: DurablePrefixCacheEvidenceSource, @unchecked Sendable {
        private let lock = NSLock()
        private var epoch: String
        private var sequence: UInt64 = 0
        private var isReady = true

        init(epoch: String) { self.epoch = epoch }

        func rotate(to newEpoch: String) {
            lock.withLock {
                epoch = newEpoch
                sequence = 0
            }
        }

        func setReady(_ ready: Bool) { lock.withLock { isReady = ready } }

        private func capabilityLocked() -> PrefixCacheV2Capability? {
            guard isReady else { return nil }
            return PrefixCacheV2Capability(
                modelId: "track4-model",
                modelAggregateHash: String(repeating: "a", count: 64),
                promptContractId: String(repeating: "b", count: 64),
                blockHashVersion: "dbk3",
                blockSize: 256,
                cacheEpoch: epoch,
                enabled: true,
                ready: true)
        }

        func prefixCacheV2Capability() -> PrefixCacheV2Capability? {
            lock.withLock { capabilityLocked() }
        }

        func takeNextPrefixCacheV2Sequence(expectedEpoch: String) -> UInt64? {
            lock.withLock {
                guard isReady, epoch == expectedEpoch else { return nil }
                sequence += 1
                return sequence
            }
        }

        func prefixCacheAdvertisement(base: PrefixCacheModelStatus)
            -> (capability: PrefixCacheV2Capability?, status: PrefixCacheModelStatus)
        {
            lock.withLock {
                (capability: capabilityLocked(), status: base)
            }
        }
    }

    private func anchor(_ tokens: UInt64) -> PrefixCacheAnchor {
        PrefixCacheAnchor(chainHash: String(repeating: "c", count: 64), tokenCount: tokens)
    }

    private func miss() -> PrefixCacheLookupResult {
        PrefixCacheLookupResult(outcome: .missAbsent, tier: .ssd, promptAnchor: anchor(256))
    }

    private func waitForMessages(_ messages: Messages, count: Int) async {
        for _ in 0 ..< 1000 where messages.snapshot.count < count {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func lookupReceipts(_ messages: [OutboundMessage]) -> [ProviderMessage.PrefixCacheLookupV2] {
        messages.compactMap { message in
            if case .prefixCacheLookupV2(let lookup) = message { return lookup }
            return nil
        }
    }

    @Test("an unmeasured SSD hit stamps the stage floor only when the opt-in is on")
    func unmeasuredSSDHitStageFloorIsOptIn() throws {
        let usage = CBv2Usage(
            promptTokens: 600,
            completionTokens: 1,
            prefixCacheOutcome: .hit,
            prefixCacheTier: .snapshot,
            prefixCacheMatchedTokens: 256,
            prefixCachePrefillTokensSaved: 256)
        let off = EngineV2RequestUsageSignal(ssdHitStageFloor: false)
        off.record(usage: usage)
        #expect(off.lookupResult?.outcome == .hit)
        #expect(off.lookupResult?.tier == .ssd)
        #expect(off.lookupResult?.stageMs == nil)

        let on = EngineV2RequestUsageSignal(ssdHitStageFloor: true)
        on.record(usage: usage)
        #expect(on.lookupResult?.stageMs == 0.0)
        #expect(on.lookupResult?.tier == .ssd)

        // A measured stage result always wins regardless of the opt-in.
        let measured = EngineV2RequestUsageSignal(ssdHitStageFloor: false)
        measured.record(usage: CBv2Usage(
            promptTokens: 600, completionTokens: 1,
            prefixCacheOutcome: .hit, prefixCacheTier: .snapshot,
            prefixCacheMatchedTokens: 256, prefixCachePrefillTokensSaved: 256))
        measured.record(stageResult: SSDPrefixCacheStageResult(
            disposition: .staged(
                matchedTokens: 256, expectedPrefillTokensSaved: 256, shortenedByCorruption: false),
            stageMs: 2.5, tier: .ssd))
        measured.record(usage: CBv2Usage(
            promptTokens: 600, completionTokens: 1,
            prefixCacheOutcome: .hit, prefixCacheTier: .snapshot,
            prefixCacheMatchedTokens: 256, prefixCachePrefillTokensSaved: 256))
        #expect(measured.lookupResult?.stageMs == 2.5)
    }

    @Test("epoch rotation drops stale receipts and restarts sequences with the advertised epoch")
    func epochRotationResyncsSequenceAndAdvert() async throws {
        let source = EpochSource(epoch: "11111111-1111-1111-1111-111111111111")
        let base = PrefixCacheModelStatus(
            modelId: "track4-model", backend: .paged, replayStrategy: .tailReplay,
            state: .ready, reason: .ready)
        let state = ProviderState()
        state.setPrefixCacheSnapshot(
            sources: ["track4-model": source], statuses: [base], runtimeIdentityAvailable: true)

        let firstAdvert = state.prefixCacheV2Advertisement()
        #expect(firstAdvert.protocolVersion == 2)
        #expect(firstAdvert.models.count == 1)
        #expect(firstAdvert.models.first?.cacheEpoch == "11111111-1111-1111-1111-111111111111")
        #expect(firstAdvert.models.first?.modelAggregateHash == String(repeating: "a", count: 64))
        #expect(firstAdvert.statuses.first?.state == .ready)

        let sequencer = PrefixCacheEvidenceSequencer(source: source)
        defer { sequencer.shutdown() }
        let messages = Messages()
        let first = try #require(sequencer.callbacks(
            requestID: "r1", nonce: "n1", send: SendHandle(messages.append)))
        first.lookup(miss())
        await waitForMessages(messages, count: 1)
        let second = try #require(sequencer.callbacks(
            requestID: "r2", nonce: "n2", send: SendHandle(messages.append)))
        second.lookup(miss())
        await waitForMessages(messages, count: 2)
        let before = lookupReceipts(messages.snapshot)
        #expect(before.map(\.requestId) == ["r1", "r2"])
        #expect(before.map(\.cacheSeq) == [1, 2])
        #expect(before.allSatisfy { $0.cacheEpoch == "11111111-1111-1111-1111-111111111111" })

        // The callback captures the capability it was created under.
        let stale = try #require(sequencer.callbacks(
            requestID: "stale", nonce: "n-stale", send: SendHandle(messages.append)))

        // Rotate the durable epoch: the state advert and sequence ledger follow,
        // and a receipt computed under the previous capability is not sent.
        source.rotate(to: "22222222-2222-2222-2222-222222222222")
        let rotatedAdvert = state.prefixCacheV2Advertisement()
        #expect(rotatedAdvert.protocolVersion == 2)
        #expect(rotatedAdvert.models.first?.cacheEpoch == "22222222-2222-2222-2222-222222222222")

        stale.lookup(miss())
        stale.terminal(.inferenceError(
            requestId: "stale", failure: InferenceFailure(code: .internalFailure, statusCode: 500)))
        // The stale callbacks captured the pre-rotation capability; its evidence
        // is dropped while its terminal still reaches the coordinator once.
        for _ in 0 ..< 100 where !messages.snapshot.contains(where: {
            if case .inferenceError(let id, _, _) = $0 { return id == "stale" }
            return false
        }) {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(lookupReceipts(messages.snapshot).map(\.requestId) == ["r1", "r2"])

        let fresh = try #require(sequencer.callbacks(
            requestID: "r3", nonce: "n3", send: SendHandle(messages.append)))
        fresh.lookup(miss())
        await waitForMessages(messages, count: 4)
        let after = lookupReceipts(messages.snapshot)
        #expect(after.map(\.requestId) == ["r1", "r2", "r3"])
        #expect(after.map(\.cacheSeq) == [1, 2, 1])
        #expect(after.last?.cacheEpoch == "22222222-2222-2222-2222-222222222222")

        // A store that is no longer ready withdraws its capability and downgrades
        // the advert to protocol 1 so the coordinator stops planning for it.
        source.setReady(false)
        let withdrawn = state.prefixCacheV2Advertisement()
        #expect(withdrawn.protocolVersion == 1)
        #expect(withdrawn.models.isEmpty)
        #expect(withdrawn.memoryModels.isEmpty)
        #expect(withdrawn.statuses.isEmpty)
    }

    private final class CapabilityBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: PrefixCacheV2Capability?

        init(_ value: PrefixCacheV2Capability) { self.value = value }

        var current: PrefixCacheV2Capability? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private func capability(
        epoch: String, contract: Character = "b"
    ) -> PrefixCacheV2Capability {
        PrefixCacheV2Capability(
            modelId: "track4-model",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractId: String(repeating: String(contract), count: 64),
            blockHashVersion: "dbk3",
            blockSize: 256,
            cacheEpoch: epoch,
            enabled: true,
            ready: true)
    }

    @Test("same-epoch capability changes and a transient withdrawal keep receipt sequences increasing")
    func sameEpochSequenceMonotonic() async throws {
        let epoch = "11111111-1111-1111-1111-111111111111"
        let box = CapabilityBox(capability(epoch: epoch))
        let sequencer = PrefixCacheEvidenceSequencer(tier: .ssd) { box.current }
        defer { sequencer.shutdown() }
        let messages = Messages()

        func send(_ request: String, nonce: String) async throws {
            let callbacks = try #require(sequencer.callbacks(
                requestID: request, nonce: nonce, send: SendHandle(messages.append)))
            callbacks.lookup(miss())
            await waitForMessages(messages, count: lookupReceipts(messages.snapshot).count + 1)
        }

        try await send("r1", nonce: "n1")
        try await send("r2", nonce: "n2")
        #expect(lookupReceipts(messages.snapshot).map(\.cacheSeq) == [1, 2])

        // Same-epoch capability change: a receipt captured under the old
        // capability is dropped, and the coordinator watermark is keyed by
        // epoch so the sequence continues rather than restarting at 1.
        let stale = try #require(sequencer.callbacks(
            requestID: "dropped", nonce: "dropped", send: SendHandle(messages.append)))
        box.current = capability(epoch: epoch, contract: "d")
        stale.lookup(miss())
        try await send("r3", nonce: "n3")
        let third = try #require(lookupReceipts(messages.snapshot).last)
        #expect(third.cacheSeq == 3)
        #expect(third.cacheEpoch == epoch)
        #expect(third.promptContractId == String(repeating: "d", count: 64))

        // A transient nil capability (provider briefly unavailable) accepts no
        // callbacks and does not reset the same-epoch sequence when it returns.
        box.current = nil
        #expect(sequencer.callbacks(
            requestID: "absent", nonce: "absent", send: SendHandle(messages.append)) == nil)
        box.current = capability(epoch: epoch, contract: "d")
        try await send("r4", nonce: "n4")
        #expect(lookupReceipts(messages.snapshot).map(\.requestId) == ["r1", "r2", "r3", "r4"])
        #expect(lookupReceipts(messages.snapshot).map(\.cacheSeq) == [1, 2, 3, 4])

        // A new epoch restarts the sequence at 1 and advertises the new epoch.
        box.current = capability(epoch: "22222222-2222-2222-2222-222222222222", contract: "d")
        try await send("r5", nonce: "n5")
        let fifth = try #require(lookupReceipts(messages.snapshot).last)
        #expect(fifth.cacheSeq == 1)
        #expect(fifth.cacheEpoch == "22222222-2222-2222-2222-222222222222")
    }

    @Test("registration advert state still carries full v2 fields without coalescing")
    func advertSnapshotCarriesStatusesAndOutcomes() {
        let source = EpochSource(epoch: "33333333-3333-3333-3333-333333333333")
        let base = PrefixCacheModelStatus(
            modelId: "track4-model", backend: .contiguous, replayStrategy: .direct,
            state: .ready, reason: .ready)
        let state = ProviderState()
        state.setPrefixCacheSnapshot(
            sources: ["track4-model": source], statuses: [base], runtimeIdentityAvailable: true)
        let advert = state.prefixCacheV2Advertisement()
        #expect(advert.protocolVersion == 2)
        #expect(advert.statuses.map(\.modelId) == ["track4-model"])
        // Donation outcomes are process-wide cumulative counts in the closed
        // vocabulary order, so only their shape is asserted here.
        let outcomeOrder = Dictionary(
            uniqueKeysWithValues: PrefixCacheDonationOutcome.allCases.enumerated().map { ($1, $0) })
        let indexes = advert.donationOutcomes.compactMap { outcomeOrder[$0.outcome] }
        #expect(indexes == indexes.sorted())
        #expect(advert.donationOutcomes.allSatisfy { $0.count > 0 })

        // With no runtime identity the snapshot downgrades and omits capabilities.
        state.setPrefixCacheSnapshot(
            sources: ["track4-model": source], statuses: [base], runtimeIdentityAvailable: false)
        let downgraded = state.prefixCacheV2Advertisement()
        #expect(downgraded.protocolVersion == 1)
        #expect(downgraded.models.isEmpty && downgraded.memoryModels.isEmpty)
    }
}
