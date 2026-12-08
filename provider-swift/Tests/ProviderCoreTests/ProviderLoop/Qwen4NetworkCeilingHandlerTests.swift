// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

#if DEBUG
/// `Qwen4NetworkPolicy` at the coordinator edge (`handleInferenceRequest`): a
/// Qwen4 network request takes the Mac's ticket at admission and gives it back
/// on every exit; past the ceiling it is refused before any work; a Mac that
/// does not qualify refuses it before any load.
@Suite("Qwen4 network ceiling at the coordinator edge", .serialized)
struct Qwen4NetworkCeilingHandlerTests {
    static let modelID = "fixture-qwen4"

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [OutboundMessage] = []
        func record(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
        var snapshot: [OutboundMessage] { lock.withLock { messages } }
        var errors: [InferenceFailure] {
            snapshot.compactMap { if case .inferenceError(_, let failure, _) = $0 { return failure }; return nil }
        }
        var completed: Bool { snapshot.contains { if case .inferenceComplete = $0 { return true }; return false } }
        var loads: Int { snapshot.filter { if case .loadModelStatus = $0 { return true }; return false }.count }
        var terminal: Bool { completed || !errors.isEmpty }
    }

    private struct Fixture {
        let loop: ProviderLoop
        let engine: PrefillScriptEngine?
        let bridge: EngineV2Bridge?
        let runtime: EngineV2Runtime?
    }

    /// A Qwen4-type model advertised by an M5 Ultra; `loaded` installs its slot.
    private func makeFixture(loaded: Bool) async throws -> Fixture {
        let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0) {
            .init(total: 64 << 30, active: 0, cache: 0, systemAvailable: 64 << 30)
        }
        let hardware = HardwareInfo(machineModel: "Mac17,1", chipName: "Apple M5 Ultra",
            chipFamily: .m5, chipTier: .ultra, memoryGb: 256, memoryAvailableGb: 250,
            cpuCores: .init(total: 32, performance: 24, efficiency: 8),
            gpuCores: 80, memoryBandwidthGbs: 819)
        let loop = try ProviderLoop(config: .init(coordinatorURL: "ws://127.0.0.1:0/unused",
            hardware: hardware,
            models: [.init(id: Self.modelID, modelType: "qwen4_moe", sizeBytes: 1, estimatedMemoryGb: 1)],
            config: .init(provider: .init(name: "qwen4-ceiling"), backend: .init(),
                          coordinator: .init(heartbeatIntervalSecs: 60))),
            attestationSigner: nil, kvBudgetForTesting: budget)
        guard loaded else { return Fixture(loop: loop, engine: nil, bridge: nil, runtime: nil) }
        let engine = PrefillScriptEngine()
        let tokenizer = CancelledPrefixTokenizer(prompt: [1, 2, 3])
        let bridge = EngineV2Bridge(engine: engine, modelId: Self.modelID,
            tokenizer: TokenizerHandle(tokenizer), eosTokenIds: [],
            kvBytesPerToken: 4_000, kvBudget: budget)
        let runtime = EngineV2Runtime()
        await runtime.register(modelId: Self.modelID, bridge: bridge)
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.installModelSlotForTesting(modelId: Self.modelID,
            container: cancelledPrefixContainer(tokenizer: tokenizer),
            tokenizer: TokenizerHandle(tokenizer), engineV2: bridge,
            sizing: .init(weightsBytes: 0, fp16KVBytesPerToken: 4_000, maxContextLength: 8192, defaultMaxTokens: 4096),
            modelType: "qwen4_moe")
        return Fixture(loop: loop, engine: engine, bridge: bridge, runtime: runtime)
    }

    private func send(_ loop: ProviderLoop, id: String, to recorder: Recorder) async throws {
        let sender = NodeKeyPair.generate()
        let request = try JSONSerialization.data(withJSONObject: [
            "model": Self.modelID, "messages": [["role": "user", "content": "fixture"]],
            "max_tokens": 1, "stream": true, "reasoning_parser": "none",
        ])
        let encrypted = try sender.encrypt(recipientPublicKey: await loop.keyPair.publicKeyBytes, plaintext: request)
        await loop.handleInferenceRequest(requestId: id, ciphertext: encrypted,
            senderPublicKey: sender.publicKeyBytes, cacheReceiptNonce: nil,
            authenticatedCacheScope: "test-tenant", send: SendHandle(recorder.record))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(1)) }
    }

    private func tearDown(_ fixture: Fixture) async {
        if let bridge = fixture.bridge { await bridge.shutdown() }
        if let runtime = fixture.runtime { _ = await runtime.unregister(modelId: Self.modelID) }
    }

    @Test func aNetworkRequestHoldsItsTicketUntilItCompletes() async throws {
        let edge = Qwen4NetworkPolicy.EdgeCounter()
        let fixture = try await makeFixture(loaded: true)
        let engine = try #require(fixture.engine)
        let recorder = Recorder()
        try await Qwen4NetworkPolicy.$qualifiesOverride.withValue(true) {
            try await Qwen4NetworkPolicy.$ceilingOverride.withValue(.init(limit: 4, counterOn: true)) {
                try await Qwen4NetworkPolicy.$edgeOverride.withValue(edge) {
                    try await send(fixture.loop, id: "n1", to: recorder)
                }
            }
        }
        try await waitUntil { !engine.continuations.isEmpty }
        let continuation = try #require(engine.continuations.first)
        #expect(edge.total == 1)
        continuation.yield(.delta(text: "a", tokens: [5], logprobs: nil))
        continuation.yield(.finished(reason: .length, usage: .init(promptTokens: 3, completionTokens: 1)))
        continuation.finish()
        try await waitUntil { recorder.completed && edge.total == 0 }
        #expect(recorder.completed)
        #expect(edge.total == 0)
        await tearDown(fixture)
    }

    @Test func aStreamThatEndsWithoutAFinishReleasesTheTicket() async throws {
        let edge = Qwen4NetworkPolicy.EdgeCounter()
        let fixture = try await makeFixture(loaded: true)
        let engine = try #require(fixture.engine)
        let recorder = Recorder()
        try await Qwen4NetworkPolicy.$qualifiesOverride.withValue(true) {
            try await Qwen4NetworkPolicy.$ceilingOverride.withValue(.init(limit: 4, counterOn: true)) {
                try await Qwen4NetworkPolicy.$edgeOverride.withValue(edge) {
                    try await send(fixture.loop, id: "n2", to: recorder)
                }
            }
        }
        try await waitUntil { !engine.continuations.isEmpty }
        #expect(edge.total == 1)
        try #require(engine.continuations.first).finish()
        try await waitUntil { recorder.terminal && edge.total == 0 }
        #expect(recorder.terminal)
        #expect(edge.total == 0)
        await tearDown(fixture)
    }

    @Test func pastTheCeilingTheRequestIsRefusedBeforeAnyWork() async throws {
        let edge = Qwen4NetworkPolicy.EdgeCounter()
        let held = try #require(edge.tryAcquire(model: "another-qwen4-build", limit: 1))
        let fixture = try await makeFixture(loaded: true)
        let engine = try #require(fixture.engine)
        let recorder = Recorder()
        try await Qwen4NetworkPolicy.$qualifiesOverride.withValue(true) {
            try await Qwen4NetworkPolicy.$ceilingOverride.withValue(.init(limit: 1, counterOn: true)) {
                try await Qwen4NetworkPolicy.$edgeOverride.withValue(edge) {
                    try await send(fixture.loop, id: "n3", to: recorder)
                }
            }
        }
        try await waitUntil { recorder.terminal }
        let failure = try #require(recorder.errors.first)
        #expect(failure.code == .capacity && failure.statusCode == 503)
        #expect(failure.rejectionReason == .slotState)
        #expect(engine.continuations.isEmpty, "no engine work for a refused request")
        #expect(edge.total == 1, "the refused request took no ticket")
        held.release()
        #expect(edge.total == 0)
        await tearDown(fixture)
    }

    @Test func theCounterOffSwitchAdmitsPastTheCeiling() async throws {
        let edge = Qwen4NetworkPolicy.EdgeCounter()
        let held = try #require(edge.tryAcquire(model: "another-qwen4-build", limit: 1))
        let fixture = try await makeFixture(loaded: true)
        let engine = try #require(fixture.engine)
        let recorder = Recorder()
        try await Qwen4NetworkPolicy.$qualifiesOverride.withValue(true) {
            try await Qwen4NetworkPolicy.$ceilingOverride.withValue(.init(limit: 1, counterOn: false)) {
                try await Qwen4NetworkPolicy.$edgeOverride.withValue(edge) {
                    try await send(fixture.loop, id: "n4", to: recorder)
                }
            }
        }
        try await waitUntil { !engine.continuations.isEmpty }
        #expect(recorder.errors.isEmpty)
        let continuation = try #require(engine.continuations.first)
        continuation.yield(.finished(reason: .length, usage: .init(promptTokens: 3, completionTokens: 0)))
        continuation.finish()
        try await waitUntil { recorder.terminal }
        held.release()
        #expect(edge.total == 0)
        await tearDown(fixture)
    }

    /// SEC-LEAD (d): Qwen4 present on this Mac but not loaded, on a Mac that does
    /// not qualify: refused (capability) BEFORE any load starts.
    @Test func aMacThatDoesNotQualifyRefusesQwen4BeforeAnyLoad() async throws {
        let edge = Qwen4NetworkPolicy.EdgeCounter()
        let fixture = try await makeFixture(loaded: false)
        let recorder = Recorder()
        try await Qwen4NetworkPolicy.$qualifiesOverride.withValue(false) {
            try await Qwen4NetworkPolicy.$edgeOverride.withValue(edge) {
                try await send(fixture.loop, id: "n5", to: recorder)
            }
        }
        try await waitUntil { recorder.terminal }
        let failure = try #require(recorder.errors.first)
        #expect(failure.code == .capacity && failure.statusCode == 503)
        #expect(failure.rejectionReason == .capability)
        #expect(recorder.loads == 0, "no load was started")
        #expect(edge.total == 0)
    }
}
#endif
