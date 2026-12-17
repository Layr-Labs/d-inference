import Foundation
import Testing

@testable import ProviderCore

/// A terminal generated-token checkpoint sits past the lookup prompt. Until
/// the coordinator protocol can verify generated-prefix anchors, the provider
/// advertises only prompt-bounded anchors and keeps the prompt receipt.
@Suite("Terminal generated checkpoint ready evidence")
struct TerminalGeneratedCheckpointEvidenceTests {
    private final class Messages: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [OutboundMessage] = []
        func append(_ value: OutboundMessage) { lock.withLock { values.append(value) } }
        var snapshot: [OutboundMessage] { lock.withLock { values } }
    }

    private static func capability() -> PrefixCacheV2Capability {
        PrefixCacheV2Capability(
            modelId: "model",
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractId: String(repeating: "b", count: 64),
            blockHashVersion: "dbk3",
            blockSize: 256,
            cacheEpoch: "11111111-1111-1111-1111-111111111111",
            enabled: true,
            ready: true,
            readyBoundaryMode: PrefixCacheV2Capability.checkpointBoundaryMode)
    }

    private func waitForMessages(_ messages: Messages, count: Int) async {
        for _ in 0 ..< 1000 where messages.snapshot.count < count {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test("a generated terminal anchor is filtered from an explicit checkpoint receipt")
    func filtersGeneratedAnchor() async throws {
        let capability = Self.capability()
        let sequencer = PrefixCacheEvidenceSequencer(terminalGeneratedEnabled: true) { capability }
        defer { sequencer.shutdown() }
        let messages = Messages()
        let callbacks = try #require(sequencer.callbacks(
            requestID: "r", nonce: "n", send: SendHandle(messages.append),
            readyBoundaryMode: PrefixCacheV2Capability.checkpointBoundaryMode))
        let prompt = PrefixCacheAnchor(
            chainHash: String(repeating: "c", count: 64), tokenCount: 4096)
        let terminal = PrefixCacheAnchor(
            chainHash: String(repeating: "d", count: 64), tokenCount: 4608)
        callbacks.lookup(PrefixCacheLookupResult(
            outcome: .missAbsent, tier: .ssd, promptAnchor: prompt))
        callbacks.ready(PrefixCacheReadyResult(
            readyTokens: 4608, requiredRecomputeTokens: 0,
            expectedPrefillTokensSaved: 4608, tier: .ssd, stageMs: 0.25,
            finalAnchor: terminal, readyAnchors: [prompt, terminal]))
        await waitForMessages(messages, count: 2)
        #expect(messages.snapshot.count == 2)
        guard messages.snapshot.count == 2,
            case .prefixCacheReadyV2(let ready) = messages.snapshot[1]
        else {
            Issue.record("expected the prompt-bounded ready receipt")
            return
        }
        #expect(ready.readyAnchors == [prompt])
        #expect(ready.requiredRecomputeTokens == 0)
        #expect(ready.expectedPrefillTokensSaved == 4096)
        #expect(ready.stageMs == 1)
        #expect(ready.tier == .ssd)
    }

    @Test("a terminal-only ready result emits no ready receipt")
    func terminalOnlyEmitsNothing() async throws {
        let capability = Self.capability()
        let sequencer = PrefixCacheEvidenceSequencer(terminalGeneratedEnabled: true) { capability }
        defer { sequencer.shutdown() }
        let messages = Messages()
        let callbacks = try #require(sequencer.callbacks(
            requestID: "r", nonce: "n", send: SendHandle(messages.append),
            readyBoundaryMode: PrefixCacheV2Capability.checkpointBoundaryMode))
        let prompt = PrefixCacheAnchor(
            chainHash: String(repeating: "c", count: 64), tokenCount: 4096)
        let terminal = PrefixCacheAnchor(
            chainHash: String(repeating: "d", count: 64), tokenCount: 4608)
        callbacks.lookup(PrefixCacheLookupResult(
            outcome: .missAbsent, tier: .ssd, promptAnchor: prompt))
        await waitForMessages(messages, count: 1)
        callbacks.ready(PrefixCacheReadyResult(
            readyTokens: 4608, requiredRecomputeTokens: 0,
            expectedPrefillTokensSaved: 4608, tier: .ssd, stageMs: 12,
            finalAnchor: terminal, readyAnchors: [terminal]))
        try await Task.sleep(for: .milliseconds(50))
        #expect(messages.snapshot.count == 1, "only the lookup receipt is sent")
    }

    @Test("with the switch off a generated terminal anchor keeps the original guard")
    func switchOffKeepsOriginalGuard() async throws {
        let capability = Self.capability()
        let sequencer = PrefixCacheEvidenceSequencer(terminalGeneratedEnabled: false) { capability }
        defer { sequencer.shutdown() }
        let messages = Messages()
        let callbacks = try #require(sequencer.callbacks(
            requestID: "r", nonce: "n", send: SendHandle(messages.append),
            readyBoundaryMode: PrefixCacheV2Capability.checkpointBoundaryMode))
        let prompt = PrefixCacheAnchor(
            chainHash: String(repeating: "c", count: 64), tokenCount: 4096)
        let terminal = PrefixCacheAnchor(
            chainHash: String(repeating: "d", count: 64), tokenCount: 4608)
        callbacks.lookup(PrefixCacheLookupResult(
            outcome: .missAbsent, tier: .ssd, promptAnchor: prompt))
        await waitForMessages(messages, count: 1)
        callbacks.ready(PrefixCacheReadyResult(
            readyTokens: 4608, requiredRecomputeTokens: 0,
            expectedPrefillTokensSaved: 4608, tier: .ssd, stageMs: 12,
            finalAnchor: terminal, readyAnchors: [prompt, terminal]))
        try await Task.sleep(for: .milliseconds(50))
        #expect(messages.snapshot.count == 1)
    }
}
