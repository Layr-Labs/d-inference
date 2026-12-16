import Foundation
import MLX
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

/// Terminal generated-token checkpoints (`DARKBLOOM_PREFIX_CHECKPOINT_GENERATED`)
/// sit past the prompt, so the ready receipt's prompt-only proof chain cannot
/// address them. The SDK publishes the full confirmed token vector with one
/// token after the terminal position; the provider extends the chain only when
/// it is longer and starts with the registered prompt hashes.
@Suite("Terminal generated checkpoint ready receipts", .serialized)
struct TerminalGeneratedCheckpointReceiptTests {
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [PrefixCacheReadyResult] = []
        func append(_ value: PrefixCacheReadyResult) { lock.withLock { values.append(value) } }
        var snapshot: [PrefixCacheReadyResult] { lock.withLock { values } }
    }

    @Test("a terminal donation with a following token extends the prompt proof and advertises the terminal anchor")
    func extendsProofAndPublishesTerminalAnchor() async throws {
        try await Device.withDefaultDevice(.cpu) {
            let f = try SSDHybridCheckpointTestFixture(tokenCount: 513)
            defer { f.remove() }
            let store = try f.makeStore(terminalGeneratedCheckpoint: true)
            defer { store.close() }
            let requestID = CBv2RequestID(70)
            let recorder = Recorder()
            let prompt = Array(f.tokens.prefix(300))
            store.registerReadyReceipt(
                requestID: requestID, promptTokens: prompt, cacheScope: "tenant-a",
                callback: recorder.append)
            #expect(store.readyReceipts[requestID]?.hashes.count == 1)
            let source = try f.source(position: 512)
            let positions = await withCheckedContinuation { continuation in
                store.donate(
                    source, requestID: requestID, tokens: f.tokens, cacheSalt: "tenant-a"
                ) { continuation.resume(returning: $0) }
            }
            #expect(positions == [512])
            #expect(store.readyReceipts[requestID]?.hashes.count == 2)
            let terminal = try #require(store.readyReceipts[requestID]?.hashes.last)
            #expect(
                terminal
                    == store.hashes(tokens: f.tokens, scope: "tenant-a")[1],
                "the extended chain includes the 256-token block ending at the terminal position")
            store.publishReady(requestID: requestID, positions: positions)
            let ready = try #require(recorder.snapshot.first)
            #expect(ready.readyTokens == 512)
            #expect(ready.finalAnchor?.tokenCount == 512)
            #expect(ready.readyAnchors.map(\.tokenCount) == [512])
            #expect(ready.expectedPrefillTokensSaved == 512)
            #expect(ready.tier == .ssd)
        }
    }

    @Test("the dropLast-shaped vector and a shorter or non-extending chain never extend the prompt proof")
    func refusesUnpaddedOrNonExtendingVectors() async throws {
        try await Device.withDefaultDevice(.cpu) {
            let f = try SSDHybridCheckpointTestFixture(tokenCount: 513)
            defer { f.remove() }
            let store = try f.makeStore(terminalGeneratedCheckpoint: true)
            defer { store.close() }
            let requestID = CBv2RequestID(71)
            let recorder = Recorder()
            store.registerReadyReceipt(
                requestID: requestID, promptTokens: Array(f.tokens.prefix(300)), cacheScope: "tenant-a",
                callback: recorder.append)
            let source = try f.source(position: 512)
            let positions = await withCheckedContinuation { continuation in
                store.donate(
                    source, requestID: requestID, tokens: Array(f.tokens.prefix(512)),
                    cacheSalt: "tenant-a"
                ) { continuation.resume(returning: $0) }
            }
            #expect(positions.isEmpty, "position == tokens.count is refused before any write")
            #expect(store.readyReceipts[requestID]?.hashes.count == 1)
            store.extendReadyReceipt(
                requestID: requestID, tokens: Array(f.tokens.prefix(300)), cacheScope: "tenant-a")
            #expect(store.readyReceipts[requestID]?.hashes.count == 1)
            var altered = f.tokens
            altered[0] = (altered[0] + 1) % 31
            store.extendReadyReceipt(
                requestID: requestID, tokens: altered, cacheScope: "tenant-a")
            #expect(store.readyReceipts[requestID]?.hashes.count == 1)
            store.publishReady(requestID: requestID, positions: [512])
            #expect(recorder.snapshot.isEmpty)
        }
    }

    private func identity(
        terminalGenerated: Bool
    ) throws -> CBv2CompleteCheckpointIdentity {
        try #require(
            PrefixCachePolicy.completeCheckpointIdentity(
                modelAggregateHash: String(repeating: "a", count: 64),
                promptContractID: String(repeating: "b", count: 64),
                binaryHash: String(repeating: "c", count: 64),
                loadedMetallibHash: String(repeating: "d", count: 64),
                osVersion: "test", mtpConfig: .init(enabled: false), assistantCodecID: "codec",
                environment: terminalGenerated
                    ? ["DARKBLOOM_PREFIX_CHECKPOINT_GENERATED": "1"] : [:],
                processEnvironment: [:]))
    }

    @Test("a switch-off store refuses a terminal file written under switch-on identity")
    func switchOffIdentityRefusesSwitchOnTerminalFile() async throws {
        try await Device.withDefaultDevice(.cpu) {
            let onIdentity = try identity(terminalGenerated: true)
            let offIdentity = try identity(terminalGenerated: false)
            #expect(onIdentity.numericsFingerprint != offIdentity.numericsFingerprint)
            let f = try SSDHybridCheckpointTestFixture(tokenCount: 513, identity: onIdentity)
            defer { f.remove() }
            let writer = try f.makeStore(terminalGeneratedCheckpoint: true)
            let source = try f.source(position: 512)
            let positions = await withCheckedContinuation { continuation in
                writer.donate(
                    source, requestID: .init(73), tokens: f.tokens, cacheSalt: "tenant-a"
                ) { continuation.resume(returning: $0) }
            }
            #expect(positions == [512])
            await writer.closeAndWait()
            let reader = try f.makeStore(
                epoch: false, terminalGeneratedCheckpoint: false, identity: offIdentity)
            let result = await reader.stage(
                requestID: .init(74), request: f.request(), reserveReadScratch: f.reserveReadScratch,
                makeImportPlan: f.plan)
            #expect(!result.staged)
            #expect(reader.stats().stagedBytesInUse == 0)
            await reader.closeAndWait()
        }
    }

    @Test("with the switch off the store writes the terminal file but leaves the prompt proof unchanged")
    func switchOffLeavesPromptProofUnchanged() async throws {
        try await Device.withDefaultDevice(.cpu) {
            let f = try SSDHybridCheckpointTestFixture(tokenCount: 513)
            defer { f.remove() }
            let store = try f.makeStore(terminalGeneratedCheckpoint: false)
            defer { store.close() }
            let requestID = CBv2RequestID(72)
            let recorder = Recorder()
            store.registerReadyReceipt(
                requestID: requestID, promptTokens: Array(f.tokens.prefix(300)), cacheScope: "tenant-a",
                callback: recorder.append)
            let source = try f.source(position: 512)
            let positions = await withCheckedContinuation { continuation in
                store.donate(
                    source, requestID: requestID, tokens: f.tokens, cacheSalt: "tenant-a"
                ) { continuation.resume(returning: $0) }
            }
            #expect(positions == [512])
            #expect(store.readyReceipts[requestID]?.hashes.count == 1)
            store.publishReady(requestID: requestID, positions: positions)
            #expect(recorder.snapshot.isEmpty, "no terminal anchor with the switch off")
        }
    }
}
