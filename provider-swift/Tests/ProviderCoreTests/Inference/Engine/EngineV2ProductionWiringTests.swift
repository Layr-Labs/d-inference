// Copyright © 2026 Eigen Labs.
//
// ContinuousBatchingV2 PRODUCTION-WIRING tests — live-isolated style:
// scripted in-process `CBv2Engine` stubs, a fabricated `ModelContainer`
// over a stub `LanguageModel`, isolated `EngineV2Runtime` instances.
// No model weights, no network, no prod anything.
//
// v0.7.5 ONE-ENGINE semantics under test:
//
//   * Slot build (`ProviderLoop.resliceAndBuildEngineV2Slot`, the
//     `ensureModelLoaded` call site): ALWAYS builds a v2 bridge — no flag,
//     no allowlist; construction failure THROWS (ERROR `engine_v2_refusal`
//     telemetry) and restores co-resident engines' KV grants exactly.
//   * KV re-slicing: a second model shrinks the first engine's grant to
//     its fair share; Σ(grants) ≤ the fleet KV budget; unload grows the
//     survivors back; a slice below the serviceability floor REFUSES the
//     load.
//   * Request routing (`MultiModelBatchSchedulerEngine`): both production
//     inits route text through the bridge; an entry with NO bridge is a
//     hard internal error (the fail-loud backstop — the legacy engine is
//     deleted).
//   * Heartbeat/cancellation: the runtime summary is the ONLY slot source;
//     grants are read live (post-re-slice), never construction-time.

import Foundation
import MLX
import MLXLMCommon
import MLXLMServer
import MLXNN
import Testing

@_spi(Benchmarking) @testable import ProviderCore
@testable import ProviderCoreFoundation

// MARK: - Scripted CBv2Engine stub (same shape as EngineV2BridgeTests)

private final class WiringScriptedEngine: CBv2Engine, @unchecked Sendable {
    enum Script {
        case throwOnSubmit(any Error)
        case stream([CBv2Event])
        case manual
    }

    private let lock = NSLock()
    private let script: Script
    private var _submitted: [CBv2Request] = []
    private var _cancelled: [CBv2RequestID] = []
    private var _shutdownCalls = 0
    private var _manualContinuation: AsyncStream<CBv2Event>.Continuation?
    private var _kvBytesCapacity: Int
    private var _capacityUpdates: [Int] = []
    /// Construction-fixed physical backend capacity (paged contract: the
    /// preallocated pool never resizes; 0 = unknown/contiguous stub).
    private let kvBytesBackendCapacity: Int

    init(script: Script, kvBytesCapacity: Int = 0, kvBytesBackendCapacity: Int = 0) {
        self.script = script
        self._kvBytesCapacity = kvBytesCapacity
        self.kvBytesBackendCapacity = kvBytesBackendCapacity
    }

    var submitted: [CBv2Request] { lock.withLock { _submitted } }
    var cancelled: [CBv2RequestID] { lock.withLock { _cancelled } }
    var shutdownCalls: Int { lock.withLock { _shutdownCalls } }
    var manualContinuation: AsyncStream<CBv2Event>.Continuation? {
        lock.withLock { _manualContinuation }
    }
    /// Every `updateKVBytesCapacity` value, in order — the re-slice trail.
    var capacityUpdates: [Int] { lock.withLock { _capacityUpdates } }

    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        let script = lock.withLock { () -> Script in
            _submitted.append(request)
            return self.script
        }
        switch script {
        case .throwOnSubmit(let error):
            throw error
        case .stream(let events):
            let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
            for event in events { continuation.yield(event) }
            continuation.finish()
            return stream
        case .manual:
            let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
            lock.withLock { _manualContinuation = continuation }
            return stream
        }
    }

    func cancel(_ id: CBv2RequestID) {
        lock.withLock { _cancelled.append(id) }
    }

    func capacity() -> CBv2CapacitySnapshot {
        lock.withLock {
            CBv2CapacitySnapshot(
                activeRequests: max(0, _submitted.count - _cancelled.count),
                waitingRequests: 0,
                kvBytesInUse: 0, kvBytesCapacity: _kvBytesCapacity,
                kvBytesBackendCapacity: kvBytesBackendCapacity, activeTokens: 0)
        }
    }

    func updateKVBytesCapacity(_ bytes: Int) {
        lock.withLock {
            _kvBytesCapacity = max(0, bytes)
            _capacityUpdates.append(max(0, bytes))
        }
    }

    func shutdown() async {
        lock.withLock { _shutdownCalls += 1 }
    }
}

// MARK: - Stub tokenizer / language model / container

private struct WiringStubTokenizer: MLXLMCommon.Tokenizer {
    var templateTokens: [Int] = [1, 2, 3, 4, 5]
    /// When set, `decode` returns this verbatim — lets the think-open
    /// injection tests simulate a Qwen3.6-style rendered prompt tail
    /// (`…assistant\n<think>\n`) without touching the default per-id
    /// behavior the logprob assertions rely on.
    var decodeOverride: String?
    /// Extra special-token ids the vocabulary resolves, beside `</s>`.
    var specialTokenIds: [String: Int] = [:]

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        Array(repeating: 0, count: text.count)
    }
    /// Deterministic per-id text ("t<id>") so logprob-entry conversion is
    /// assertable (mirrors the EngineV2BridgeTests stub).
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        if let decodeOverride { return decodeOverride }
        return tokenIds.map { "t\($0)" }.joined()
    }
    func convertTokenToId(_ token: String) -> Int? { specialTokenIds[token] ?? ["</s>": 2][token] }
    func convertIdToToken(_ id: Int) -> String? {
        if id == 2 { return "</s>" }
        guard id >= 0, id < 128, let scalar = UnicodeScalar(id) else { return nil }
        return String(Character(scalar))
    }
    var bosToken: String? { nil }
    var eosToken: String? { "</s>" }
    var unknownToken: String? { nil }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        templateTokens
    }
}

/// Minimal `LanguageModel` so a real `ModelContainer` can exist in tests.
/// Never forward-passed: the slot-build tests run with hooks installed
/// (container snapshot skipped) and the routing tests never touch it.
private final class WiringStubLanguageModel: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }
    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private struct WiringStubProcessorError: Error {}

private struct WiringStubProcessor: UserInputProcessor {
    func prepare(input: UserInput) async throws -> LMInput {
        throw WiringStubProcessorError()
    }
}

private func makeStubContainer() -> ModelContainer {
    ModelContainer(
        context: ModelContext(
            configuration: ModelConfiguration(id: "test/stub-model"),
            model: WiringStubLanguageModel(),
            processor: WiringStubProcessor(),
            tokenizer: WiringStubTokenizer()
        ))
}

// MARK: - Telemetry capture

private final class WiringTelemetrySink: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [TelemetryEvent] = []
    var events: [TelemetryEvent] { lock.withLock { _events } }
    func callback() -> @Sendable (TelemetryEvent) -> Void {
        { [weak self] event in
            guard let self else { return }
            self.lock.withLock { self._events.append(event) }
        }
    }
}

// MARK: - Builder-call counter

private final class BuilderCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.withLock { _calls } }
    func increment() { lock.withLock { _calls += 1 } }
}

/// Thread-safe recorder for the kvBytesCapacity grants handed to the hooks.
private final class GrantRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _granted: [Int] = []
    var granted: [Int] { lock.withLock { _granted } }
    func record(_ capacity: Int) { lock.withLock { _granted.append(capacity) } }
}

// MARK: - Shared builders

private let wiringGiB: UInt64 = 1024 * 1024 * 1024
/// Deterministic machine memory for every re-slice in this file.
private let wiringPhysicalBytes: UInt64 = 64 * wiringGiB
/// makeWiringLoop's configured reserve (memory_reserve_gb = 1).
private let wiringReserveBytes: UInt64 = 1 * wiringGiB

private func makeWiringLoop(
    engineV2MaxConcurrent: UInt64 = 4,
    engineV2MaxConcurrentByModel: [String: UInt64] = [:],
    kvBackend: String = "auto"
) throws -> ProviderLoop {
    let config = ProviderLoopConfig(
        coordinatorURL: "ws://127.0.0.1:0/ignored",
        hardware: HardwareInfo(
            machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
            memoryGb: 128, memoryAvailableGb: 124,
            cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
            gpuCores: 40, memoryBandwidthGbs: 546
        ),
        models: [],
        config: ProviderConfig(
            provider: ProviderSettings(name: "engine-v2-wiring-test", memoryReserveGB: 1),
            backend: BackendSettings(
                idleTimeoutMins: 0, maxModelSlots: 3,
                engineV2MaxConcurrent: engineV2MaxConcurrent,
                engineV2MaxConcurrentByModel: engineV2MaxConcurrentByModel,
                engineV2KVBackend: kvBackend),
            coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)
        )
    )
    // Scripted engines allocate no weights. Keep admission on the same
    // simulated machine as re-slicing, independent of the CI host's RAM.
    let budget = ScriptedProviderMemory.budget(
        physicalBytes: wiringPhysicalBytes, configReserveBytes: wiringReserveBytes)
    return try ProviderLoop(
        config: config, attestationSigner: nil,
        kvBudgetForTesting: budget)
}

private func makeBridge(
    engine: WiringScriptedEngine,
    modelId: String = "gemma-4-26b-qat-4bit",
    kvBytesPerToken: Int = 0,
    kvBackendKind: EngineV2KVBackendKind = .contiguous
) -> EngineV2Bridge {
    EngineV2Bridge(
        engine: engine,
        modelId: modelId,
        tokenizer: TokenizerHandle(WiringStubTokenizer()),
        eosTokenIds: [2],
        kvBytesPerToken: kvBytesPerToken,
        kvBackendKind: kvBackendKind
    )
}

private func makeConstraintVerifiedWiringTokenizer() -> TokenizerHandle {
    TokenizerHandle(
        WiringStubTokenizer(),
        toolConstraintContractVerified: true)
}

private func makeSizing(
    weightsGiB: UInt64, kvRate: Int = 20_480, maxContext: Int = 131_072
) -> SlotSizingSnapshot {
    SlotSizingSnapshot(
        weightsBytes: Int(weightsGiB * wiringGiB),
        fp16KVBytesPerToken: kvRate,
        maxContextLength: maxContext,
        defaultMaxTokens: 4096)
}

private func makeOpenAIRequest(model: String = "gemma-4-26b-qat-4bit") -> OpenAIChatCompletionRequest {
    OpenAIChatCompletionRequest(
        model: model,
        messages: [OpenAIChatMessage(role: .user, content: .text("hi"))]
    )
}

/// Collect a server-engine event stream into a comparable shape.
private enum RecordedServerEvent: Equatable {
    case logprobs([SSETokenLogprob])
    case content(String)
    case parsed(ParsedReasoning)
    case info(prompt: Int, completion: Int)
}

private func recordServerStream(
    _ stream: AsyncThrowingStream<MLXServerGenerationEvent, Error>
) async throws -> [RecordedServerEvent] {
    var events: [RecordedServerEvent] = []
    for try await event in stream {
        switch event {
        case .logprobs(let entries): events.append(.logprobs(entries))
        case .content(let text):
            events.append(.content(text))
        case .parsed(let parsed):
            events.append(.parsed(parsed))
        case .info(let info):
            events.append(.info(prompt: info.promptTokens, completion: info.completionTokens))
        case .toolCall, .toolCallDelta:
            continue
        }
    }
    return events
}

// MARK: - Slot build (the ensureModelLoaded call site)

@Suite("EngineV2 production wiring: v2-only slot build")
struct EngineV2SlotBuildTests {

    /// The configuration the slot factory builds (`productionMTPConfig`): request-probe mode at cap 4 only for exact
    /// Gemma QAT on native live KV with a stateless assistant, off M5 Ultra; every other case keeps today's values.
    @Test("the slot factory builds request-probe mode only for exact Gemma QAT on native live KV")
    func slotFactoryBuildsRequestProbeModeOnlyForGemmaQAT() {
        func build(
            _ modelID: String, stateful: Bool = false, benchmark: Bool = false,
            kv: EngineV2KVQuantizationSelection = .native
        ) -> CBv2MTPConfig {
            EngineV2SlotFactory.productionMTPConfig(
                hasAssistant: true, usesRequestStatefulDrafter: stateful, modelID: modelID,
                hasBenchmarkVerificationOverride: benchmark, liveKVPrecision: kv,
                verification: (.automatic, 8), acceptance: .exact, chipName: "Apple M5 Max")
        }
        let qat = build("gemma-4-26b-qat-4bit")
        #expect(qat.requestProbeDepth == 2)
        #expect(qat.maxDraftTokens == 4 && qat.fixedDraftTokens == nil)
        #expect(qat.verificationMode == .automatic && qat.maxAutomaticRectangularTokens == 8)
        // Quantized live KV has no ordinary-decode chaining: the adaptive controller at depth one, as before.
        for kv in EngineV2KVQuantizationSelection.allCases where kv != .native {
            let quantized = build("gemma-4-26b-qat-4bit", kv: kv)
            #expect(quantized.requestProbeDepth == nil, "\(kv)")
            let prior = MTPAutomaticVerificationPolicy.draftDepthPolicy(
                usesRequestStatefulDrafter: false, modelID: "gemma-4-26b-qat-4bit", chipName: "Apple M5 Max")
            #expect(quantized.maxDraftTokens == prior.maximum && quantized.fixedDraftTokens == prior.fixed)
        }
        // Other stateless Gemma and explicit offline verification controls: fixed depth one.
        for config in [build("gemma-4-26b-8bit"), build("gemma-4-26b-qat-4bit", benchmark: true)] {
            #expect(config.requestProbeDepth == nil)
            #expect(config.maxDraftTokens == CBv2MTPConfig.testedMaxDraftTokens && config.fixedDraftTokens == 1)
        }
        // Request-stateful assistants (Qwen): their own controller, unchanged.
        let qwen = build("qwen3.8-27b", stateful: true)
        #expect(qwen.requestProbeDepth == nil)
        #expect(qwen.maxDraftTokens == CBv2MTPConfig.testedMaxDraftTokens && qwen.fixedDraftTokens == nil)
        #expect(!EngineV2SlotFactory.productionMTPConfig(
            hasAssistant: false, usesRequestStatefulDrafter: false, modelID: "gemma-4-26b-qat-4bit",
            hasBenchmarkVerificationOverride: false, liveKVPrecision: .native,
            verification: (.automatic, 8), acceptance: .exact).enabled)
    }

    /// Every chip probes unless the setting is `0`. M5 Ultra then drafts two tokens every round for a lone request
    /// and none for two or more; the others have their own earlier policy.
    @Test func gemmaProbesOnEveryChipAndZeroGivesTheFixedRule() {
        func build(_ chip: String, _ setting: String? = nil) -> CBv2MTPConfig {
            EngineV2SlotFactory.productionMTPConfig(
                hasAssistant: true, usesRequestStatefulDrafter: false, modelID: "gemma-4-26b-qat-4bit",
                hasBenchmarkVerificationOverride: false, liveKVPrecision: .native,
                verification: (.automatic, 3), acceptance: .exact,
                environment: setting.map { [MTPAutomaticVerificationPolicy.gemmaRequestProbeEnvironmentKey: $0] } ?? [:],
                chipName: chip)
        }
        let fixed = build("Apple M5 Ultra", "0")
        #expect(fixed.requestProbeDepth == nil)
        #expect(fixed.maxDraftTokens == 2 && fixed.fixedDraftTokens == 2)
        #expect(fixed.fixedDraftTokensByDecodeRows == [MTPAutomaticVerificationPolicy.gemmaM5UltraLoneDrafts, 0])
        #expect(fixed.maxDraftPromptTokens == MTPAutomaticVerificationPolicy.gemmaM5UltraMaxDraftPromptTokens)
        for setting in [nil, "", "off", "1", " On ", "true", "yes"] as [String?] {
            let probed = build("Apple M5 Ultra", setting)
            #expect(probed.requestProbeDepth == 2 && probed.maxDraftTokens == 4)
            #expect(probed.fixedDraftTokens == nil && probed.fixedDraftTokensByDecodeRows == nil)
        }
        for chip in ["Apple M5 Max", "Apple M3 Ultra", "Apple M4 Max", "Apple M2 Ultra"] {
            #expect(build(chip).requestProbeDepth == 2, "\(chip)")
            #expect(build(chip, "1").requestProbeDepth == 2, "\(chip)")
            #expect(build(chip, "0").requestProbeDepth == nil, "\(chip)")
        }
        #expect(build("Apple M5 Max", "0").fixedDraftTokensByDecodeRows == [2, 0])
        #expect(build("Apple M4 Max", "0").fixedDraftTokens == nil)
        // Either value of the M5 Ultra constant reaches that chip alone.
        for drafts in [0, 2] {
            let ultra = MTPAutomaticVerificationPolicy.gemmaTwoDrafts(
                chipName: "Apple M5 Ultra", m5UltraLoneRow: true, m5UltraLoneDrafts: drafts)
            #expect(ultra?.byDecodeRows == [drafts, 0] && ultra?.tokens == 3)
            let max = MTPAutomaticVerificationPolicy.gemmaTwoDrafts(
                chipName: "Apple M5 Max", m5UltraLoneRow: true, m5UltraLoneDrafts: drafts)
            #expect(max?.byDecodeRows == [2, 0])
        }
    }

    /// `DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS=1` on M5 Ultra: a lone request's probe is as without it and two to
    /// four requests draft by the table; with the probe off the table holds for every width.
    @Test func gemmaGroupDraftsKeepTheLoneProbe() {
        func build(_ chip: String, group: Bool, probe: String? = nil, kv: EngineV2KVQuantizationSelection = .native)
            -> CBv2MTPConfig
        {
            EngineV2SlotFactory.productionMTPConfig(
                hasAssistant: true, usesRequestStatefulDrafter: false, modelID: "gemma-4-26b-qat-4bit",
                hasBenchmarkVerificationOverride: false, liveKVPrecision: kv,
                verification: (.automatic, 8), acceptance: .exact,
                environment: probe.map { [MTPAutomaticVerificationPolicy.gemmaRequestProbeEnvironmentKey: $0] } ?? [:],
                chipName: chip, groupDrafts: group)
        }
        let (off, on) = (build("Apple M5 Ultra", group: false), build("Apple M5 Ultra", group: true))
        #expect(off.maxSpeculativeBatch == 1 && off.probedDraftTokensByDecodeRows == nil)
        #expect(on.maxSpeculativeBatch == 4 && on.probedDraftTokensByDecodeRows == [2, 2, 1, 1, 0])
        #expect(on.requestProbeDepth == off.requestProbeDepth && on.requestProbeDepth == 2)
        #expect(on.maxDraftTokens == off.maxDraftTokens && on.fixedDraftTokens == nil)
        #expect(build("Apple M5 Max", group: true).probedDraftTokensByDecodeRows == nil)
        #expect(build("Apple M5 Max", group: true).maxSpeculativeBatch == 1)
        let fixed = build("Apple M5 Ultra", group: true, probe: "0")
        #expect(fixed.requestProbeDepth == nil && fixed.probedDraftTokensByDecodeRows == nil)
        #expect(fixed.fixedDraftTokens == 2 && fixed.maxSpeculativeBatch == 8)
    }

    @Test("production bounds adaptive Gemma QAT depth without widening other stateless models")
    func productionMTPDepthModeFollowsDrafterCapability() {
        for modelID in [nil, "gemma-4-26b-qat-4bit", "qwen3.8-27b"] as [String?] {
            let stateful = MTPAutomaticVerificationPolicy.draftDepthPolicy(
                usesRequestStatefulDrafter: true, modelID: modelID)
            #expect(stateful.fixed == nil)
            #expect(stateful.maximum == CBv2MTPConfig.testedMaxDraftTokens)
        }
        let qat = MTPAutomaticVerificationPolicy.draftDepthPolicy(
            usesRequestStatefulDrafter: false, modelID: "gemma-4-26b-qat-4bit", gemmaTwoDrafts: false)
        #expect(qat.fixed == nil)
        #expect(qat.maximum == 1)
        let twoDrafts = MTPAutomaticVerificationPolicy.draftDepthPolicy(
            usesRequestStatefulDrafter: false, modelID: "gemma-4-26b-qat-4bit",
            chipName: "Apple M5 Ultra", gemmaTwoDrafts: true)
        #expect(twoDrafts.fixed == 2)
        #expect(twoDrafts.maximum == 2)
        for modelID in [nil, "gemma-4-26b-8bit", "gemma-4-26b-qat-4bit-copy",
            "GEMMA-4-26B-QAT-4BIT", " gemma-4-26b-qat-4bit "] as [String?]
        {
            let stateless = MTPAutomaticVerificationPolicy.draftDepthPolicy(
                usesRequestStatefulDrafter: false, modelID: modelID)
            #expect(stateless.fixed == MTPAutomaticVerificationPolicy.initialDraftTokens)
            #expect(stateless.maximum == CBv2MTPConfig.testedMaxDraftTokens)
        }
    }

    @Test("explicit QAT verification benchmark retains fixed depth one")
    func benchmarkMTPDepthRetainsFixedControl() {
        let policy = MTPAutomaticVerificationPolicy.draftDepthPolicy(
            usesRequestStatefulDrafter: false, modelID: "gemma-4-26b-qat-4bit",
            hasBenchmarkVerificationOverride: true)
        let configuration = CBv2MTPConfig(
            enabled: true, maxDraftTokens: policy.maximum, fixedDraftTokens: policy.fixed)
        #expect(configuration.enabled)
        #expect(configuration.fixedDraftTokens == 1)
        #expect(configuration.maxDraftTokens == CBv2MTPConfig.testedMaxDraftTokens)
    }

    @Test("slot build is unconditional: builds, registers, and streams translated events")
    func slotBuildAlwaysBuildsRegistersAndStreams() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "Hello", tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                eosTokenIds: [2],
                physicalMemoryBytes: wiringPhysicalBytes,
                makeEngine: { _, _ in engine }))

        let bridge = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            modelType: "gemma4",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: makeSizing(weightsGiB: 15)
        )

        // Registered with the runtime BEFORE the slot goes live.
        #expect(await runtime.bridge(forModel: "gemma-4-26b-qat-4bit") === bridge)

        // The bridge streams the translated events (legacy GenerationEvent
        // framing) from the scripted engine.
        var sawChunk = false
        var sawInfo = false
        let stream = await bridge.submit(
            request: ChatCompletionRequest(
                model: "gemma-4-26b-qat-4bit",
                messages: [ChatMessage(role: "user", content: "hi")]))
        for await event in stream {
            switch event {
            case .logprobs: break
            case .chunk(let text):
                #expect(text == "Hello")
                sawChunk = true
            case .info(let prompt, let completion, _, _):
                #expect(prompt == 5)
                #expect(completion == 1)
                sawInfo = true
            case .error(let message):
                Issue.record("unexpected error event: \(message)")
            case .terminal(let cause, let message, _, _):
                Issue.record("unexpected terminal event: \(cause.rawValue) \(message)")
            }
        }
        #expect(sawChunk)
        #expect(sawInfo)
        try #require(engine.submitted.count == 1)
        // Tokenization went through the tokenizer's chat-template path.
        #expect(engine.submitted[0].promptTokens == [1, 2, 3, 4, 5])
    }

    @Test("single-model box gets the FULL fleet KV budget (never a static split)")
    func singleModelGetsFullBudget() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                eosTokenIds: [2],
                physicalMemoryBytes: wiringPhysicalBytes,
                makeEngine: { _, grant in
                    recorder.record(grant)
                    return WiringScriptedEngine(script: .manual, kvBytesCapacity: grant)
                }))

        let sizing = makeSizing(weightsGiB: 15)
        _ = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            modelType: "gemma4",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizing
        )
        let expected = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: wiringPhysicalBytes,
            residentWeightBytes: UInt64(sizing.weightsBytes),
            configReserveBytes: wiringReserveBytes)
        #expect(recorder.granted == [Int(expected)])
    }

    @Test("engine construction failure THROWS + ERROR engine_v2_refusal; nothing registered")
    func constructionFailureRefusesLoudly() async throws {
        struct InitFailure: Error {}
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let telemetry = WiringTelemetrySink()
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                emitTelemetry: telemetry.callback(),
                physicalMemoryBytes: wiringPhysicalBytes,
                makeEngine: { _, _ in throw InitFailure() }))

        await #expect(throws: InitFailure.self) {
            _ = try await loop.resliceAndBuildEngineV2SlotForTesting(
                modelId: "gpt-oss-20b",
                modelType: "gpt_oss",
                container: makeStubContainer(),
                tokenizer: TokenizerHandle(WiringStubTokenizer()),
                sizing: makeSizing(weightsGiB: 12, kvRate: 24_576)
            )
        }
        // Nothing registered — the load fails; there is no legacy fallback.
        #expect(await runtime.bridge(forModel: "gpt-oss-20b") == nil)
        let events = telemetry.events
        #expect(events.count == 1)
        #expect(events.first?.kind == .engineHealth)
        #expect(events.first?.severity == .error)
        #expect(events.first?.fields?["operation"]?.description == "engine_v2_refusal")
        #expect(events.first?.fields?["reason"]?.description == "engine_init_failed")
        #expect(events.first?.fields?["model"]?.description == "gpt-oss-20b")
        #expect(events.first?.fields?["error_class"]?.description.contains("InitFailure") == true)
    }


    @Test("production factory: unsupported model class throws (→ refusal)")
    func productionFactoryRejectsUnsupportedModel() {
        // A module that is neither Gemma4TextModel nor GPTOSSModel must throw
        // BEFORE any engine machinery is built — the factory catch turns this
        // into the ERROR refusal.
        #expect(throws: EngineV2ProductionError.self) {
            _ = try EngineV2Factory.makeProductionEngine(
                model: WiringStubLanguageModel(),
                tokenizer: WiringStubTokenizer(),
                kvBytesCapacity: 1 << 20,
                maxConcurrentRequests: Int(BackendSettings.defaultEngineV2MaxConcurrent)
            )
        }
    }

    @Test("production factory: zero KV headroom throws (→ refusal)")
    func productionFactoryRejectsZeroKVHeadroom() {
        #expect(throws: EngineV2ProductionError.self) {
            _ = try EngineV2Factory.makeProductionEngine(
                model: WiringStubLanguageModel(),
                tokenizer: WiringStubTokenizer(),
                kvBytesCapacity: 0,
                maxConcurrentRequests: Int(BackendSettings.defaultEngineV2MaxConcurrent)
            )
        }
    }

    @Test("kvBytesCapacity clamp: a ceiling above physical RAM is capped")
    func kvBytesCapacityClamp() {
        let physical: UInt64 = 16 * 1024 * 1024 * 1024  // 16 GiB
        // A sane budget passes through untouched.
        #expect(EngineV2Factory.clampKVBytesCapacity(
            4 * 1024 * 1024 * 1024, physicalBytes: physical) == 4 * 1024 * 1024 * 1024)
        // A ceiling larger than physical is clamped to physical.
        #expect(EngineV2Factory.clampKVBytesCapacity(
            Int.max, physicalBytes: physical) == Int(physical))
        // Negative degrades to 0 (the > 0 guard then rejects it upstream).
        #expect(EngineV2Factory.clampKVBytesCapacity(-1, physicalBytes: physical) == 0)
    }

    @Test("configured concurrency reaches the bridge (box-wide + per-model override)")
    func concurrencyConfigReachesBridge() async throws {
        let loop = try makeWiringLoop(
            engineV2MaxConcurrent: 6,
            engineV2MaxConcurrentByModel: ["gpt-oss-20b": 2])
        let runtime = EngineV2Runtime()
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                eosTokenIds: [2],
                physicalMemoryBytes: wiringPhysicalBytes,
                makeEngine: { _, grant in
                    WiringScriptedEngine(script: .manual, kvBytesCapacity: grant)
                }))

        // Per-model override wins for gpt-oss-20b…
        let gptoss = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gpt-oss-20b",
            modelType: "gpt_oss",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: makeSizing(weightsGiB: 12, kvRate: 24_576)
        )
        #expect(await gptoss.backendSlotCapacity().maxConcurrency == 2)

        // …and the box-wide value covers everything else. Heartbeat
        // max_concurrency reports the effective per-slot value.
        let gemma = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            modelType: "gemma4",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: makeSizing(weightsGiB: 15)
        )
        #expect(await gemma.backendSlotCapacity().maxConcurrency == 6)
    }
}

// MARK: - KV re-slicing across loads/unloads

@Suite("EngineV2 production wiring: KV re-slicing", .serialized)
struct EngineV2ReslicingWiringTests {
    /// Run alone: a failed native fence intentionally remains process-retained.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_GLM5_RETAINED_RESLICE"] == "1"))
    func glmNativeFenceFailureKeepsNewcomerAndShrunkSurvivor() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        let (bridge, survivor, _) = try await buildAndInstallSlotA(loop, runtime: runtime,
            recorder: recorder, engines: { _, grant in WiringScriptedEngine(script: .manual, kvBytesCapacity: grant) })
        let oldGrant = await bridge.engineKVBytesCapacity()
        await loop.setEngineV2SlotHooksForTesting(.init(eosTokenIds: [2], physicalMemoryBytes: wiringPhysicalBytes,
            makeEngine: { _, _ in throw GLM5NextManagedLoadError.retirementUnproven }))
        let newcomer = EngineV2NewcomerBox(makeStubContainer())
        await loop.acquireResliceGate()
        await #expect(throws: GLM5NextManagedLoadError.retirementUnproven) {
            try await loop.resliceAndBuildEngineV2Bundle(modelId: "failed-native-glm", modelType: "glm5_next",
                isVLM: false, modelDirectory: nil, newcomer: newcomer, tokenizer: TokenizerHandle(WiringStubTokenizer()),
                targetSizing: makeSizing(weightsGiB: 12, kvRate: 24_576, maxContext: 131_072),
                specDecPreparation: .init(artifact: nil, status: .disabled(.configDisabled, configured: false)))
        }
        await loop.releaseResliceGate()
        #expect(newcomer.container != nil)
        let shrunkGrant = await bridge.engineKVBytesCapacity()
        #expect(shrunkGrant < oldGrant)
        #expect(survivor.shutdownCalls == 0)
        #expect(GLM5NextLoadFaultState.isRetained)
        // The GLM fence no longer blocks other families' reclamation; the
        // retained newcomer's weights + grant are charged to the fleet budget.
        #expect(ProviderLoop.nativeProcessAllowsReclamation())
        #expect(GLM5NextLoadFaultState.retainedResidentBytes >= 12 * wiringGiB)
        // A survivor regrow cannot reclaim memory the retained owner holds.
        await loop.resliceGrowSurvivorsForTesting()
        let regrown = await bridge.engineKVBytesCapacity()
        #expect(regrown < oldGrant && regrown - shrunkGrant < 1 << 20)
        GLM5NextLoadFaultState.retain([loop, survivor])
    }

    init() {
        // unloadModel / updateAggregateCapacity read MLX GPU counters.
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    /// Install slot A via the real build path, returning its engine + the
    /// grants recorder.
    private func buildAndInstallSlotA(
        _ loop: ProviderLoop, runtime: EngineV2Runtime, recorder: GrantRecorder,
        engines: @escaping @Sendable (String, Int) -> WiringScriptedEngine
    ) async throws -> (bridge: EngineV2Bridge, engine: WiringScriptedEngine, sizing: SlotSizingSnapshot) {
        let enginesBox = EngineBox()
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                eosTokenIds: [2],
                physicalMemoryBytes: wiringPhysicalBytes,
                makeEngine: { modelId, grant in
                    recorder.record(grant)
                    let engine = engines(modelId, grant)
                    enginesBox.append(engine)
                    return engine
                }))
        let sizingA = makeSizing(weightsGiB: 15, kvRate: 20_480, maxContext: 262_144)
        let bridgeA = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            modelType: "gemma4",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingA
        )
        await loop.installModelSlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeA,
            sizing: sizingA,
            modelType: "gemma4")
        return (bridgeA, enginesBox.all[0], sizingA)
    }

    private final class EngineBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _engines: [WiringScriptedEngine] = []
        var all: [WiringScriptedEngine] { lock.withLock { _engines } }
        func append(_ engine: WiringScriptedEngine) { lock.withLock { _engines.append(engine) } }
    }

    @Test("second load shrinks A to its fair share; Σ(grants) ≤ fleet budget")
    func secondLoadShrinksFirstEngine() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        let (bridgeA, engineA, sizingA) = try await buildAndInstallSlotA(
            loop, runtime: runtime, recorder: recorder,
            engines: { _, grant in WiringScriptedEngine(script: .manual, kvBytesCapacity: grant) })
        let grantA0 = await bridgeA.engineKVBytesCapacity()

        // Load B (gpt-oss): A must SHRINK to its fair share before B's
        // engine is built, and B's grant is its own fair share.
        let sizingB = makeSizing(weightsGiB: 12, kvRate: 24_576, maxContext: 131_072)
        let bridgeB = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gpt-oss-20b",
            modelType: "gpt_oss",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingB
        )
        await loop.installModelSlotForTesting(
            modelId: "gpt-oss-20b",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeB,
            sizing: sizingB,
            modelType: "gpt_oss")

        // Expected fair shares from the same pure policy.
        let fleetBudget = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: wiringPhysicalBytes,
            residentWeightBytes: UInt64(sizingA.weightsBytes + sizingB.weightsBytes),
            configReserveBytes: wiringReserveBytes)
        let targets = EngineV2KVSizing.resliceGrants(
            existing: [
                .init(
                    modelId: "gemma-4-26b-qat-4bit",
                    fp16KVBytesPerToken: sizingA.fp16KVBytesPerToken,
                    maxContextLength: sizingA.maxContextLength)
            ],
            newcomer: .init(
                modelId: "gpt-oss-20b",
                fp16KVBytesPerToken: sizingB.fp16KVBytesPerToken,
                maxContextLength: sizingB.maxContextLength),
            fleetKVBudgetBytes: fleetBudget)

        let grantA1 = await bridgeA.engineKVBytesCapacity()
        let grantB = await bridgeB.engineKVBytesCapacity()
        #expect(grantA1 == targets["gemma-4-26b-qat-4bit"])
        #expect(grantB == targets["gpt-oss-20b"])
        #expect(grantA1 < grantA0)
        #expect(UInt64(grantA1 + grantB) <= fleetBudget)
        // The shrink flowed through the engine's resize hook.
        #expect(engineA.capacityUpdates.last == grantA1)
        // Both models share ∝ rate × min(context, 131_072): gemma's 262k
        // context is capped, so the weights are 20480×131072 vs 24576×131072
        // — gemma gets the SMALLER share despite the longer context.
        #expect(grantA1 < grantB)
    }

    @Test("unload grows the survivor back to the FULL fleet budget")
    func unloadRegrowsSurvivor() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        let (bridgeA, engineA, sizingA) = try await buildAndInstallSlotA(
            loop, runtime: runtime, recorder: recorder,
            engines: { _, grant in WiringScriptedEngine(script: .manual, kvBytesCapacity: grant) })

        let sizingB = makeSizing(weightsGiB: 12, kvRate: 24_576, maxContext: 131_072)
        let bridgeB = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gpt-oss-20b",
            modelType: "gpt_oss",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingB
        )
        await runtime.register(modelId: "gpt-oss-20b", bridge: bridgeB)
        await loop.installModelSlotForTesting(
            modelId: "gpt-oss-20b",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeB,
            sizing: sizingB,
            modelType: "gpt_oss")
        let shrunkA = await bridgeA.engineKVBytesCapacity()

        // Unload B: A grows back to the full budget under ITS weights alone.
        await loop.unloadModel("gpt-oss-20b")
        let grownA = await bridgeA.engineKVBytesCapacity()
        let fullBudget = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: wiringPhysicalBytes,
            residentWeightBytes: UInt64(sizingA.weightsBytes),
            configReserveBytes: wiringReserveBytes)
        #expect(grownA == Int(fullBudget))
        #expect(grownA > shrunkA)
        #expect(engineA.capacityUpdates.last == grownA)
    }

    @Test("fixed-reference co-residency preserves physical clamp diagnostics")
    func fixedReferenceCoResidencyStrandsThenDefers() async throws {
        // Explicit fixed-slab reference engines retain their construction
        // capacity. Production segmented engines are covered separately.
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        let telemetry = WiringTelemetrySink()
        let enginesBox = EngineBox()
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                eosTokenIds: [2],
                emitTelemetry: telemetry.callback(),
                physicalMemoryBytes: wiringPhysicalBytes,
                kvBackendKindByModel: [
                    "gemma-4-26b-qat-4bit": .paged,
                    "gpt-oss-20b": .paged,
                ],
                makeEngine: { _, grant in
                    recorder.record(grant)
                    let engine = WiringScriptedEngine(
                        script: .manual,
                        kvBytesCapacity: grant,
                        // Demand-shaped pool, capped below the logical grant.
                        kvBytesBackendCapacity: grant * 3 / 5)
                    enginesBox.append(engine)
                    return engine
                }))

        let sizingA = makeSizing(weightsGiB: 15, kvRate: 20_480, maxContext: 262_144)
        let bridgeA = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            modelType: "gemma4",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingA)
        await loop.installModelSlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeA,
            sizing: sizingA,
            modelType: "gemma4")
        let engineA = enginesBox.all[0]
        let grantA0 = recorder.granted[0]
        let poolA = grantA0 * 3 / 5
        #expect(await bridgeA.kvBackendKind == .paged)
        #expect(await bridgeA.kvBackendPoolBytes() == UInt64(poolA))
        // A lone slot has not been re-sliced, so there is no residue to
        // report yet — its ceiling IS its pool, by construction.
        #expect(await bridgeA.pagedPoolResizeShortfall() == nil)

        // ---- Load paged B: A's ledger shrinks past its own pool. ----
        let sizingB = makeSizing(weightsGiB: 12, kvRate: 24_576, maxContext: 131_072)
        let bridgeB = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gpt-oss-20b",
            modelType: "gpt_oss",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingB)
        await loop.installModelSlotForTesting(
            modelId: "gpt-oss-20b",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeB,
            sizing: sizingB,
            modelType: "gpt_oss")
        #expect(await bridgeB.kvBackendKind == .paged)

        let fleetBudget2 = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: wiringPhysicalBytes,
            residentWeightBytes: UInt64(sizingA.weightsBytes + sizingB.weightsBytes),
            configReserveBytes: wiringReserveBytes)
        let targets = EngineV2KVSizing.resliceGrants(
            existing: [
                .init(
                    modelId: "gemma-4-26b-qat-4bit",
                    fp16KVBytesPerToken: sizingA.fp16KVBytesPerToken,
                    maxContextLength: sizingA.maxContextLength)
            ],
            newcomer: .init(
                modelId: "gpt-oss-20b",
                fp16KVBytesPerToken: sizingB.fp16KVBytesPerToken,
                maxContextLength: sizingB.maxContextLength),
            fleetKVBudgetBytes: fleetBudget2)
        let targetA = try #require(targets["gemma-4-26b-qat-4bit"])
        let targetB = try #require(targets["gpt-oss-20b"])

        // The ledger contract is unchanged: the shrink reaches the engine
        // unclamped and the pool does not move a byte.
        #expect(targetA < poolA)
        #expect(engineA.capacityUpdates.last == targetA)
        #expect(await bridgeA.engineKVBytesCapacity() == targetA)
        #expect(await bridgeA.kvBackendPoolBytes() == UInt64(poolA))
        #expect(await bridgeB.engineKVBytesCapacity() == targetB)

        // …and the shrink's residue is now named: physical KV A still owns
        // after its share was cut. A ledger-only shrink frees nothing, so
        // callers must never bank these bytes.
        let afterLoad = try #require(await bridgeA.pagedPoolResizeShortfall())
        #expect(afterLoad.poolBytes == poolA)
        #expect(afterLoad.requestedBytes == targetA)
        #expect(afterLoad.strandedBytes == poolA - targetA)
        #expect(afterLoad.deferredGrowthBytes == 0)
        #expect(!afterLoad.isExact)

        // DEFECT PIN (migration plan §15). This is the whole reason a pool
        // resize is a release blocker: Σ(logical grants) ≤ fleet budget
        // still holds, but Σ(PHYSICAL pools) does not — A's slabs were
        // sized against a box that no longer exists. When the resize lands
        // this assertion MUST be inverted, not deleted.
        let poolB = await bridgeB.kvBackendPoolBytes()
        #expect(UInt64(targetA + targetB) <= fleetBudget2)
        #expect(UInt64(poolA) + poolB > fleetBudget2)

        // ---- Unload B: the regrow is deferred, not honoured. ----
        await loop.unloadModel("gpt-oss-20b")
        let regrowTarget = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: wiringPhysicalBytes,
            residentWeightBytes: UInt64(sizingA.weightsBytes),
            configReserveBytes: wiringReserveBytes)
        #expect(regrowTarget > UInt64(poolA))
        #expect(engineA.capacityUpdates.last == poolA)
        #expect(await bridgeA.engineKVBytesCapacity() == poolA)
        #expect(await bridgeA.kvBackendPoolBytes() == UInt64(poolA))
        #expect(await bridgeA.slotKVBytesClaim() == poolA)

        let afterUnload = try #require(await bridgeA.pagedPoolResizeShortfall())
        #expect(afterUnload.requestedBytes == Int(regrowTarget))
        #expect(afterUnload.deferredGrowthBytes == Int(regrowTarget) - poolA)
        #expect(afterUnload.strandedBytes == 0)

        // Both residues surfaced, in order, as operator-visible signals —
        // the substitute for a canary fleet.
        let clamps = telemetry.events.filter {
            $0.fields?["operation"]?.description == "paged_pool_resize_clamped"
        }
        #expect(clamps.map { $0.fields?["reason"]?.description } == [
            "unreclaimed_shrink", "deferred_grow",
        ])
        #expect(clamps.allSatisfy { $0.severity == .warn })
        #expect(clamps.allSatisfy { $0.fields?["kv_backend"]?.description == "paged" })
        #expect(clamps.allSatisfy {
            $0.fields?["model"]?.description == "gemma-4-26b-qat-4bit"
        })
        // Raw bytes, never a ratio (Main's ruling): the denominator ships
        // with every delta, so share-of-pool is derivable and the overflow
        // magnitude survives — a clamped ratio would read 1.0 for both of
        // these and lose exactly the number co-residency is diagnosed by.
        // Asserting the values back is what proves all three are emitted.
        #expect(clamps.allSatisfy {
            $0.fields?["pool_bytes"]?.description == String(poolA)
        })
        let shrinkEvent = try #require(clamps.first)
        #expect(shrinkEvent.fields?["pool_stranded_bytes"]?.description
            == String(poolA - targetA))
        #expect(shrinkEvent.fields?["pool_deferred_growth_bytes"]?.description == "0")
        let regrowEvent = try #require(clamps.last)
        #expect(regrowEvent.fields?["pool_deferred_growth_bytes"]?.description
            == String(Int(regrowTarget) - poolA))
        #expect(regrowEvent.fields?["pool_stranded_bytes"]?.description == "0")
    }

    @Test("fixed-reference and contiguous co-residency retain their distinct resize contracts")
    func mixedFixedReferenceContiguousReslice() async throws {
        // This scripted fixed-reference pool remains supported for native
        // tests. No provider serving factory constructs it.
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        let enginesBox = EngineBox()
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                eosTokenIds: [2],
                physicalMemoryBytes: wiringPhysicalBytes,
                kvBackendKindByModel: ["gemma-4-26b-qat-4bit": .paged],
                makeEngine: { modelId, grant in
                    recorder.record(grant)
                    let engine = WiringScriptedEngine(
                        script: .manual,
                        kvBytesCapacity: grant,
                        // Paged slot: pool capped below the logical grant.
                        kvBytesBackendCapacity: modelId == "gemma-4-26b-qat-4bit"
                            ? grant * 3 / 5 : 0)
                    enginesBox.append(engine)
                    return engine
                }))

        let sizingA = makeSizing(weightsGiB: 15, kvRate: 20_480, maxContext: 262_144)
        let bridgeA = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            modelType: "gemma4",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingA)
        await loop.installModelSlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeA,
            sizing: sizingA,
            modelType: "gemma4")
        let engineA = enginesBox.all[0]
        let grantA0 = recorder.granted[0]
        let poolA = UInt64(grantA0 * 3 / 5)
        #expect(await bridgeA.kvBackendKind == .paged)
        #expect(await bridgeA.kvBackendPoolBytes() == poolA)
        // Fleet accounting reads pool truth for the paged slot, not the
        // (larger) logical ledger.
        #expect(await bridgeA.slotKVBytesClaim() == Int(poolA))

        // Load contiguous B: A's admission ledger shrinks to its fair
        // share; the physical pool is untouched.
        let sizingB = makeSizing(weightsGiB: 12, kvRate: 24_576, maxContext: 131_072)
        let bridgeB = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gpt-oss-20b",
            modelType: "gpt_oss",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingB)
        await loop.installModelSlotForTesting(
            modelId: "gpt-oss-20b",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeB,
            sizing: sizingB,
            modelType: "gpt_oss")
        let engineB = enginesBox.all[1]
        #expect(await bridgeB.kvBackendKind == .contiguous)

        let fleetBudget2 = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: wiringPhysicalBytes,
            residentWeightBytes: UInt64(sizingA.weightsBytes + sizingB.weightsBytes),
            configReserveBytes: wiringReserveBytes)
        let targets = EngineV2KVSizing.resliceGrants(
            existing: [
                .init(
                    modelId: "gemma-4-26b-qat-4bit",
                    fp16KVBytesPerToken: sizingA.fp16KVBytesPerToken,
                    maxContextLength: sizingA.maxContextLength)
            ],
            newcomer: .init(
                modelId: "gpt-oss-20b",
                fp16KVBytesPerToken: sizingB.fp16KVBytesPerToken,
                maxContextLength: sizingB.maxContextLength),
            fleetKVBudgetBytes: fleetBudget2)
        let targetA = try #require(targets["gemma-4-26b-qat-4bit"])
        let targetB = try #require(targets["gpt-oss-20b"])
        // The two-model fair share sits below the pool here, so the shrink
        // reaches the engine unclamped — and the pool still never moved.
        #expect(UInt64(targetA) < poolA)
        #expect(engineA.capacityUpdates.last == targetA)
        #expect(await bridgeA.engineKVBytesCapacity() == targetA)
        #expect(await bridgeA.kvBackendPoolBytes() == poolA)
        #expect(await bridgeB.engineKVBytesCapacity() == targetB)
        // The paged slot is holding physical KV its share no longer covers.
        #expect(
            await bridgeA.pagedPoolResizeShortfall()?.strandedBytes
                == Int(poolA) - targetA)
        // A contiguous slot resizes ledger and physical capacity together,
        // so it has no residue to report at all.
        #expect(await bridgeB.pagedPoolResizeShortfall() == nil)

        // Unload the PAGED slot: the contiguous survivor's regrow target is
        // the FULL fleet budget under its own weights, and — unlike its
        // paged neighbour, whose identical regrow clamps to pool truth — it
        // takes every byte.
        await loop.unloadModel("gemma-4-26b-qat-4bit")
        // With the unmeasured gemma gone, the surviving set is {gpt-oss-20b}
        // and the activation reserve relaxes to its measured floor
        // (unloadModel refreshes BEFORE the regrow) — the survivor's regrow
        // is sized against that relaxed reserve, gaining the difference over
        // the flat default.
        let regrowB = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: wiringPhysicalBytes,
            residentWeightBytes: UInt64(sizingB.weightsBytes),
            activationReserveBytes: UnifiedMemoryCap.resolvedActivationReserveBytes(
                modelIDs: ["gpt-oss-20b"]),
            configReserveBytes: wiringReserveBytes)
        #expect(regrowB > UInt64(targetB))
        #expect(engineB.capacityUpdates.last == Int(regrowB))
        #expect(await bridgeB.engineKVBytesCapacity() == Int(regrowB))
        #expect(await bridgeB.slotKVBytesClaim() == Int(regrowB))
        #expect(await bridgeB.pagedPoolResizeShortfall() == nil)
    }

    @Test("restore-on-throw: B's construction failure restores A's grant EXACTLY")
    func constructionFailureRestoresGrants() async throws {
        struct BFailure: Error {}
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        let (bridgeA, engineA, _) = try await buildAndInstallSlotA(
            loop, runtime: runtime, recorder: recorder,
            engines: { _, grant in WiringScriptedEngine(script: .manual, kvBytesCapacity: grant) })
        let grantA0 = await bridgeA.engineKVBytesCapacity()

        // Swap the hooks: B's builder throws AFTER A has been shrunk.
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                eosTokenIds: [2],
                physicalMemoryBytes: wiringPhysicalBytes,
                makeEngine: { _, _ in throw BFailure() }))

        await #expect(throws: BFailure.self) {
            _ = try await loop.resliceAndBuildEngineV2SlotForTesting(
                modelId: "gpt-oss-20b",
                modelType: "gpt_oss",
                container: makeStubContainer(),
                tokenizer: TokenizerHandle(WiringStubTokenizer()),
                sizing: makeSizing(weightsGiB: 12, kvRate: 24_576, maxContext: 131_072)
            )
        }

        // A was shrunk for the attempt, then restored to the EXACT prior
        // grant — the capacityUpdates trail shows shrink → restore.
        #expect(await bridgeA.engineKVBytesCapacity() == grantA0)
        let updates = engineA.capacityUpdates
        #expect(updates.count == 2)
        #expect(updates.first ?? 0 < grantA0)
        #expect(updates.last == grantA0)
        // B never registered.
        #expect(await runtime.bridge(forModel: "gpt-oss-20b") == nil)
    }

    @Test("serviceability floor: a slice below 1 GiB per slot REFUSES the load (reslice_floor)")
    func resliceFloorRefusesLoad() async throws {
        // A 16 GiB "machine": cap = min(0.9×16, 16−2) = 14 GiB. After slot
        // A's 6 GiB of weights the budget is 14 − 6 − 5.5 (activation
        // reserve) = 2.5 GiB — A loads. Adding B's 6 GiB zeroes it
        // (14 − 12 − 5.5 < 0), so any two-way slice lands below the 1 GiB
        // floor. (An 8 GiB machine no longer works as this fixture: its
        // 6 GiB cap minus the 5.5 GiB reserve cannot clear the floor for
        // even ONE slot — the deliberate consequence of the v0.8.0 reserve
        // raise for the smallest boxes.)
        let tinyPhysical: UInt64 = 16 * wiringGiB
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let telemetry = WiringTelemetrySink()
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.setEngineV2SlotHooksForTesting(
            ProviderLoop.EngineV2SlotHooks(
                eosTokenIds: [2],
                emitTelemetry: telemetry.callback(),
                physicalMemoryBytes: tinyPhysical,
                makeEngine: { _, grant in
                    WiringScriptedEngine(script: .manual, kvBytesCapacity: grant)
                }))

        // Slot A exists with a small grant already.
        let sizingA = makeSizing(weightsGiB: 6, kvRate: 20_480)
        let bridgeA = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            modelType: "gemma4",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingA
        )
        await loop.installModelSlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeA,
            sizing: sizingA,
            modelType: "gemma4")
        let grantA0 = await bridgeA.engineKVBytesCapacity()

        // Loading B would slice both below the serviceability floor →
        // REFUSED (503-shaped modelLoadFailed), A untouched, ERROR telemetry
        // with reason reslice_floor.
        await #expect(throws: InferenceError.self) {
            _ = try await loop.resliceAndBuildEngineV2SlotForTesting(
                modelId: "gpt-oss-20b",
                modelType: "gpt_oss",
                container: makeStubContainer(),
                tokenizer: TokenizerHandle(WiringStubTokenizer()),
                sizing: makeSizing(weightsGiB: 6, kvRate: 24_576)
            )
        }
        #expect(await bridgeA.engineKVBytesCapacity() == grantA0)
        let refusal = telemetry.events.first {
            $0.fields?["operation"]?.description == "engine_v2_refusal"
        }
        #expect(refusal?.severity == .error)
        #expect(refusal?.fields?["reason"]?.description == "reslice_floor")
        #expect(await runtime.bridge(forModel: "gpt-oss-20b") == nil)
    }

    @Test("regression: a regrow parked on the re-slice gate cannot interleave mid-load")
    func regrowParkedOnGateCannotInterleaveMidLoad() async throws {
        // The reviewer-flagged race: the idle monitor's unloadModel →
        // resliceGrowSurvivors runs from its own task, NOT under the
        // isLoadingAny load gate. Without the re-slice gate it could run
        // in the middle of a load's shrink → build → install stretch —
        // recompute over the survivor ALONE (the newcomer's slot isn't
        // installed yet) and re-inflate it to the full single-model budget
        // while the newcomer holds its own grant: Σ(grants) > fleet budget.
        //
        // Deterministic shape: hold the gate via the seam (standing in for
        // an in-flight load), park a regrow behind it, install the
        // newcomer while the gate is held (as the real load does), then
        // release. The parked regrow must (a) mutate NOTHING while the
        // gate is held and (b) recompute over BOTH slots after release.
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        let (bridgeA, engineA, sizingA) = try await buildAndInstallSlotA(
            loop, runtime: runtime, recorder: recorder,
            engines: { _, grant in WiringScriptedEngine(script: .manual, kvBytesCapacity: grant) })
        let updatesBeforeRace = engineA.capacityUpdates.count

        // "Load in flight": the gate is held, A already shrunk to its
        // two-model share and B's engine built with its own grant — but
        // B's slot not yet installed (the exact mid-stretch state).
        await loop.acquireResliceGateForTesting()
        let sizingB = makeSizing(weightsGiB: 12, kvRate: 24_576, maxContext: 131_072)
        let fleetBudget = UnifiedMemoryCap.kvBudgetBytes(
            physicalBytes: wiringPhysicalBytes,
            residentWeightBytes: UInt64(sizingA.weightsBytes + sizingB.weightsBytes),
            configReserveBytes: wiringReserveBytes)
        let targets = EngineV2KVSizing.resliceGrants(
            existing: [
                .init(
                    modelId: "gemma-4-26b-qat-4bit",
                    fp16KVBytesPerToken: sizingA.fp16KVBytesPerToken,
                    maxContextLength: sizingA.maxContextLength)
            ],
            newcomer: .init(
                modelId: "gpt-oss-20b",
                fp16KVBytesPerToken: sizingB.fp16KVBytesPerToken,
                maxContextLength: sizingB.maxContextLength),
            fleetKVBudgetBytes: fleetBudget)
        let targetA = try #require(targets["gemma-4-26b-qat-4bit"])
        let targetB = try #require(targets["gpt-oss-20b"])
        await bridgeA.updateKVBytesCapacity(targetA)  // the load's shrink

        // The idle-unload regrow fires NOW, mid-stretch.
        let regrow = Task { await loop.resliceGrowSurvivorsForTesting() }
        // Give it ample time to run if it were NOT parked (without the
        // gate it completes in microseconds and re-inflates A).
        try await Task.sleep(for: .milliseconds(100))
        #expect(
            engineA.capacityUpdates.count == updatesBeforeRace + 1,
            "regrow must be parked while the gate is held — no grant mutation")
        #expect(await bridgeA.engineKVBytesCapacity() == targetA)

        // The load completes its stretch: B's engine + slot installed,
        // gate released.
        let engineB = WiringScriptedEngine(script: .manual, kvBytesCapacity: targetB)
        let bridgeB = EngineV2Bridge(
            engine: engineB,
            modelId: "gpt-oss-20b",
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            eosTokenIds: [2])
        await runtime.register(modelId: "gpt-oss-20b", bridge: bridgeB)
        await loop.installModelSlotForTesting(
            modelId: "gpt-oss-20b",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeB,
            sizing: sizingB,
            modelType: "gpt_oss")
        await loop.releaseResliceGateForTesting()
        await regrow.value

        // The parked regrow recomputed over BOTH slots: fair shares stand
        // (no full-single-model re-inflation), Σ ≤ budget.
        let grantA = await bridgeA.engineKVBytesCapacity()
        let grantB = await bridgeB.engineKVBytesCapacity()
        #expect(grantA == targetA, "regrow must not re-inflate A past its two-model share")
        #expect(grantB == targetB)
        #expect(UInt64(grantA + grantB) <= fleetBudget)
    }

    @Test("heartbeat reads CURRENT grants: budget max tracks the re-sliced ceiling")
    func heartbeatTracksReslicedGrants() async throws {
        let rate = 20_480
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let recorder = GrantRecorder()
        let (bridgeA, _, sizingA) = try await buildAndInstallSlotA(
            loop, runtime: runtime, recorder: recorder,
            engines: { _, grant in WiringScriptedEngine(script: .manual, kvBytesCapacity: grant) })
        await runtime.register(modelId: "gemma-4-26b-qat-4bit", bridge: bridgeA)

        func v2BudgetMax() async throws -> Int64 {
            await loop.updateAggregateCapacity()
            let capacity = try #require(await loop.backendCapacityForTesting())
            let slot = try #require(
                capacity.slots.first(where: { $0.model == "gemma-4-26b-qat-4bit" }))
            return slot.activeTokenBudgetMax
        }

        // Alone on the box: the heartbeat reports the full-budget grant.
        let grantA0 = await bridgeA.engineKVBytesCapacity()
        #expect(try await v2BudgetMax() == Int64(grantA0 / rate))

        // A second v2 slot loads: A's engine grant is RE-SLICED (shrunk);
        // the heartbeat must report the CURRENT grant, not the construction
        // figure.
        let sizingB = makeSizing(weightsGiB: 12, kvRate: 24_576, maxContext: 131_072)
        let bridgeB = try await loop.resliceAndBuildEngineV2SlotForTesting(
            modelId: "gpt-oss-20b",
            modelType: "gpt_oss",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            sizing: sizingB
        )
        await loop.installModelSlotForTesting(
            modelId: "gpt-oss-20b",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridgeB,
            sizing: sizingB,
            modelType: "gpt_oss")

        let grantA1 = await bridgeA.engineKVBytesCapacity()
        #expect(grantA1 < grantA0)
        #expect(try await v2BudgetMax() == Int64(grantA1 / rate))
        // The heartbeat carries BOTH v2 slots (and nothing else).
        await loop.updateAggregateCapacity()
        let capacity = try #require(await loop.backendCapacityForTesting())
        #expect(Set(capacity.slots.map(\.model)) == ["gemma-4-26b-qat-4bit", "gpt-oss-20b"])
        _ = sizingA
    }
}

// MARK: - Request routing (inference handler + local endpoint shapes)

@Suite("EngineV2 production wiring: request routing")
struct EngineV2RequestRoutingTests {

    @Test("coordinator registryProvider path routes through the bridge")
    func coordinatorPathRoutesThroughBridge() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "Hello", tokens: [10], logprobs: nil),
            .delta(text: " world", tokens: [11], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 2)),
        ]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: makeConstraintVerifiedWiringTokenizer(),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            })

        let stream = try await providerEngine.streamChatCompletion(request: makeOpenAIRequest())
        let events = try await recordServerStream(stream)
        #expect(events.dropLast() == [.content("Hello"), .content(" world")])
        #expect(events.last == .info(prompt: 5, completion: 2))
        #expect(engine.submitted.count == 1)
        #expect(engine.submitted[0].promptTokens == [1, 2, 3, 4, 5])
    }

    /// Builds a provider engine whose stub tokenizer "renders" the given
    /// prompt tail, backed by a scripted close-only (Qwen3.6-style)
    /// thinking stream.
    private func makeThinkProbeEngine(
        decodedTail: String, modelType: String = "qwen3_next"
    ) -> (WiringScriptedEngine, MultiModelBatchSchedulerEngine) {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "step one ", tokens: [10], logprobs: nil),
            .delta(text: "step two</think>Answer", tokens: [11], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 2)),
        ]))
        let bridge = makeBridge(engine: engine, modelId: "qwen3.6-test")
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "qwen3.6-test": .init(
                        tokenizer: TokenizerHandle(
                            WiringStubTokenizer(decodeOverride: decodedTail)),
                        modelType: modelType,
                        engineV2Bridge: bridge)
                ]
            })
        return (engine, providerEngine)
    }

    @Test("a pre-opened think prompt injects a synthetic <think> ahead of close-only output")
    func preOpenedThinkPromptInjectsSyntheticOpen() async throws {
        let (engine, providerEngine) = makeThinkProbeEngine(
            decodedTail: "<|im_start|>assistant\n<think>\n")
        var request = makeOpenAIRequest(model: "qwen3.6-test")
        request.stream = true
        request.reasoningParser = .qwen3

        let stream = try await providerEngine.streamChatCompletion(request: request)
        let events = try await recordServerStream(stream)
        // The marker precedes the model's output; the downstream streaming
        // think parser consumes it as a state transition and then streams
        // each reasoning delta the moment it arrives (the TTFT fix).
        #expect(events == [
            .content("<think>"),
            .content("step one "),
            .content("step two</think>Answer"),
            .info(prompt: 5, completion: 2),
        ])
        // The marker is synthetic — it must never reach the engine/prompt.
        #expect(engine.submitted.count == 1)
    }

    @Test("no injection without a pre-opened think tail")
    func plainPromptTailDoesNotInject() async throws {
        let (_, providerEngine) = makeThinkProbeEngine(
            decodedTail: "<|im_start|>assistant\n")
        var request = makeOpenAIRequest(model: "qwen3.6-test")
        request.stream = true
        request.reasoningParser = .qwen3

        let stream = try await providerEngine.streamChatCompletion(request: request)
        let events = try await recordServerStream(stream)
        #expect(events.first == .content("step one "))
    }

    @Test("a plain tail keeps close-only Qwen output undecided", arguments: ["qwen3_5", "qwen3_5_moe"])
    func plainPromptTailKeepsCloseOnlyQwenUndecided(modelType: String) async throws {
        let (_, providerEngine) = makeThinkProbeEngine(
            decodedTail: "<|im_start|>assistant\n", modelType: modelType)
        var request = makeOpenAIRequest(model: "qwen3.6-test")
        request.stream = true
        request.reasoningParser = .qwen3

        let stream = try await providerEngine.streamChatCompletion(request: request)
        let events = try await recordServerStream(stream)
        #expect(events.first == .content("step one "))
    }

    @Test("a plain Qwen3-VL Instruct tail seeds content state ahead of output")
    func plainQwen3VLPromptTailSeedsContent() async throws {
        let (_, providerEngine) = makeThinkProbeEngine(
            decodedTail: "<|im_start|>assistant\n", modelType: "qwen3_vl_moe")
        var request = makeOpenAIRequest(model: "qwen3.6-test")
        request.stream = true
        request.reasoningParser = .qwen3

        let stream = try await providerEngine.streamChatCompletion(request: request)
        let events = try await recordServerStream(stream)
        #expect(events.first == .content("<think></think>"))
        #expect(events.dropFirst().first == .content("step one "))
    }

    @Test("no injection for a non-think reasoning parser even with a pre-opened tail")
    func nonThinkParserDoesNotInject() async throws {
        let (_, providerEngine) = makeThinkProbeEngine(
            decodedTail: "<|im_start|>assistant\n<think>\n")
        var request = makeOpenAIRequest(model: "qwen3.6-test")
        request.stream = true
        request.reasoningParser = .gemma4

        let stream = try await providerEngine.streamChatCompletion(request: request)
        let events = try await recordServerStream(stream)
        #expect(events.first == .content("step one "))
    }

    @Test("required tool choice installs a CBv2 grammar before submission")
    func requiredToolChoiceInstallsGrammar() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "plain answer", tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 2)),
        ]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: makeConstraintVerifiedWiringTokenizer(),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            })
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [.init(role: .user, content: .text("hello"))],
            tools: [.init(function: .init(name: "calculate"))],
            toolChoice: .mode(.required))

        var emitted: [MLXServerGenerationEvent] = []
        do {
            let stream = try await providerEngine.streamChatCompletion(request: request)
            for try await event in stream {
                emitted.append(event)
            }
            Issue.record("scripted engine bypass should still fail validation")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(
                error == .toolChoiceViolation(
                    "forced tool_choice produced visible text before a validated call"))
        }
        #expect(emitted.isEmpty)
        #expect(engine.submitted.count == 1)
        #expect(engine.submitted[0].tokenConstraint?.mode == .required)
    }

    @Test("required tool choice rejects an unpinned template contract before submit")
    func requiredToolChoiceRejectsUnpinnedTemplate() async throws {
        let engine = WiringScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            })
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [.init(role: .user, content: .text("hello"))],
            tools: [.init(function: .init(name: "calculate"))],
            toolChoice: .mode(.required))

        do {
            _ = try await providerEngine.streamChatCompletion(request: request)
            Issue.record("expected pinned prompt-contract rejection")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(
                error == .invalidToolPayload(
                    "inference-enforced tool_choice requires the pinned Gemma prompt contract"))
        }
        #expect(engine.submitted.isEmpty)
    }

    @Test("required Qwen tool choice is parsed and validated before exposure")
    func requiredQwenToolChoiceUsesFailClosedPostValidation() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(
                text: "<tool_call>\n<function=get_weather>\n</function>\n</tool_call>",
                tokens: [10], logprobs: nil),
            .finished(
                reason: .stop,
                usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "qwen3.8-27b": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "qwen3_5",
                        engineV2Bridge: bridge)
                ]
            })
        let request = OpenAIChatCompletionRequest(
            model: "qwen3.8-27b",
            messages: [.init(role: .user, content: .text("weather"))],
            tools: [.init(function: .init(name: "get_weather"))],
            toolChoice: .mode(.required),
            toolCallParser: "qwen3_coder")

        let stream = try await providerEngine.streamChatCompletion(request: request)
        var events: [MLXServerGenerationEvent] = []
        for try await event in stream { events.append(event) }

        #expect(events.contains { event in
            guard case .toolCall(let call) = event else { return false }
            return call.function.name == "get_weather"
                && call.function.arguments.isEmpty
        })
        #expect(engine.submitted.count == 1)
        #expect(engine.submitted[0].tokenConstraint == nil)
    }

    @Test("required Qwen tool choice rejects an unframed JSON parser before submit")
    func requiredQwenToolChoiceRejectsParserOverride() async throws {
        let engine = WiringScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "qwen3.8-27b": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "qwen3_5",
                        engineV2Bridge: bridge)
                ]
            })
        let request = OpenAIChatCompletionRequest(
            model: "qwen3.8-27b",
            messages: [.init(role: .user, content: .text("weather"))],
            tools: [.init(function: .init(name: "get_weather"))],
            toolChoice: .mode(.required),
            toolCallParser: "json")

        do {
            _ = try await providerEngine.streamChatCompletion(request: request)
            Issue.record("expected Qwen parser mismatch rejection")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(error == .invalidToolPayload(
                "inference-enforced structured tool_choice requires the native model's framed or XML tool parser"))
        }
        #expect(engine.submitted.isEmpty)
    }

    @Test("required Qwen tool choice drops framing newlines around validated parallel calls")
    func requiredQwenToolChoiceDropsFramingWhitespace() async throws {
        for (model, modelType) in [("qwen35-dense", "qwen3_5"), ("qwen35-moe", "qwen3_5_moe")] {
            let engine = WiringScriptedEngine(script: .stream([
                .delta(text: "\n" + Self.qwenWeatherCall("Paris"), tokens: [10], logprobs: nil),
                .delta(text: "\n", tokens: [11], logprobs: nil),
                .delta(text: Self.qwenWeatherCall("Rome") + "\n", tokens: [12], logprobs: nil),
                .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 3)),
            ]))
            let stream = try await Self.qwenForcedEngine(engine, model: model, modelType: modelType)
                .streamChatCompletion(request: Self.qwenForcedRequest(model: model))
            var cities: [MLXLMCommon.JSONValue?] = []
            var content = ""
            for try await event in stream {
                switch event {
                case .toolCall(let call): cities.append(call.function.arguments["city"])
                case .content(let text): content += text
                case .parsed(let parsed): content += parsed.content
                default: continue
                }
            }
            #expect(cities == [.string("Paris"), .string("Rome")], "\(modelType)")
            #expect(content.isEmpty, "\(modelType)")
        }
    }

    @Test("required Qwen tool choice still refuses prose that follows framing newlines")
    func requiredQwenToolChoiceRefusesProseAfterWhitespace() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "\n\nSure, checking.\n" + Self.qwenWeatherCall("Paris"), tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        var emitted: [MLXServerGenerationEvent] = []
        do {
            let stream = try await Self.qwenForcedEngine(engine, model: "qwen35-dense", modelType: "qwen3_5")
                .streamChatCompletion(request: Self.qwenForcedRequest(model: "qwen35-dense"))
            for try await event in stream { emitted.append(event) }
            Issue.record("expected forced tool_choice prose rejection")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(error == .toolChoiceViolation(
                "forced tool_choice produced visible text before a validated call"))
        }
        #expect(emitted.isEmpty)
    }

    @Test("required Qwen tool choice refuses output that is only framing whitespace")
    func requiredQwenToolChoiceRefusesWhitespaceOnlyOutput() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "\n", tokens: [10], logprobs: nil),
            .delta(text: " \r", tokens: [11], logprobs: nil),
            .delta(text: "\n", tokens: [12], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 3)),
        ]))
        var emitted: [MLXServerGenerationEvent] = []
        do {
            let stream = try await Self.qwenForcedEngine(engine, model: "qwen35-moe", modelType: "qwen3_5_moe")
                .streamChatCompletion(request: Self.qwenForcedRequest(model: "qwen35-moe"))
            for try await event in stream { emitted.append(event) }
            Issue.record("expected a missing forced call to fail")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(error == .toolChoiceViolation("model did not emit the required tool call"))
        }
        #expect(emitted.isEmpty)
    }

    private static func qwenWeatherCall(_ city: String) -> String {
        "<tool_call>\n<function=get_weather>\n<parameter=city>\n\(city)\n</parameter>\n</function>\n</tool_call>"
    }

    private static func qwenForcedEngine(
        _ engine: WiringScriptedEngine, model: String, modelType: String
    ) -> MultiModelBatchSchedulerEngine {
        let bridge = makeBridge(engine: engine, modelId: model)
        return MultiModelBatchSchedulerEngine(registryProvider: { @Sendable in
            [model: .init(tokenizer: TokenizerHandle(WiringStubTokenizer()), modelType: modelType,
                engineV2Bridge: bridge)]
        })
    }

    private static func qwenForcedRequest(model: String) -> OpenAIChatCompletionRequest {
        OpenAIChatCompletionRequest(
            model: model,
            messages: [.init(role: .user, content: .text("weather in Paris and Rome"))],
            tools: [.init(function: .init(name: "get_weather", parameters: .object([
                "type": .string("object"),
                "properties": .object(["city": .object(["type": .string("string")])]),
                "required": .array([.string("city")]),
            ])))],
            toolChoice: .mode(.required))
    }

    @Test("auto mode returns malformed tagged output as visible text")
    func autoToolParseFallbackIsVisible() async throws {
        let malformed =
            #"<|tool_call>call:bad{payload:[}<tool_call|>"#
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: malformed, tokens: [10], logprobs: nil),
            .finished(
                reason: .stop,
                usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: makeConstraintVerifiedWiringTokenizer(),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            })
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [.init(role: .user, content: .text("hello"))],
            tools: [.init(function: .init(name: "calculate"))],
            toolChoice: .mode(.auto))

        let stream = try await providerEngine.streamChatCompletion(request: request)
        var content = ""
        for try await event in stream {
            if case .content(let text) = event { content += text }
        }
        #expect(content == malformed)
        #expect(engine.submitted.first?.tokenConstraint == nil)
    }

    @Test("named tool choice rejects a parsed different function")
    func namedToolChoiceRejectsDifferentFunction() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(
                text: "<tool_call><function=get_current_weather>"
                    + "<parameter=location>Boston</parameter></function></tool_call>",
                tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: makeConstraintVerifiedWiringTokenizer(),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            })
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [.init(role: .user, content: .text("weather"))],
            tools: [.init(function: .init(name: "calculate"))],
            toolChoice: .function(name: "calculate"))

        var emitted: [MLXServerGenerationEvent] = []
        do {
            let stream = try await providerEngine.streamChatCompletion(request: request)
            for try await event in stream {
                emitted.append(event)
            }
            Issue.record("expected named tool_choice mismatch")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(
                error == .toolChoiceViolation(
                    "forced tool_choice produced visible text before a validated call"))
        }
        #expect(emitted.isEmpty)
    }

    @Test("constrained Gemma rejects a mismatched parser before submit")
    func constrainedToolChoiceRejectsParserOverride() async throws {
        let engine = WiringScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            })
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [.init(role: .user, content: .text("weather"))],
            tools: [.init(function: .init(name: "calculate"))],
            toolChoice: .mode(.required),
            toolCallParser: "json")
        do {
            _ = try await providerEngine.streamChatCompletion(request: request)
            Issue.record("expected parser mismatch rejection")
        } catch let error as MultiModelBatchSchedulerEngineError {
            #expect(error == .invalidToolPayload(
                "inference-enforced Gemma tool_choice requires the gemma tool parser"))
        }
        #expect(engine.submitted.isEmpty)
    }

    @Test("forced tool choice rejects multimodal requests before media work")
    func forcedToolChoiceRejectsMultimodalRequest() async throws {
        let engine = WiringScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        container: makeStubContainer(),
                        isVLM: true,
                        engineV2Bridge: bridge)
                ]
            })
        for choice: OpenAIToolChoice in [
            .mode(.required), .function(name: "calculate"),
        ] {
            let request = OpenAIChatCompletionRequest(
                model: "gemma-4-26b-qat-4bit",
                messages: [.init(
                    role: .user,
                    content: .parts([
                        .text("describe"),
                        .imageURL("data:image/png;base64,AA=="),
                    ]))],
                tools: [.init(function: .init(name: "calculate"))],
                toolChoice: choice)

            do {
                _ = try await providerEngine.streamChatCompletion(request: request)
                Issue.record("expected forced multimodal tool choice rejection")
            } catch let error as MultiModelBatchSchedulerEngineError {
                #expect(error == .invalidToolPayload(
                    "inference-enforced tool_choice is not supported for multimodal requests",
                    refusal: .unsupportedForcedToolChoice))
            }
        }
        #expect(engine.submitted.isEmpty)
    }

    @Test("tool choice none is admitted on the multimodal path")
    func noneToolChoiceIsAdmittedForMultimodalRequest() async throws {
        let engine = WiringScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        container: makeStubContainer(),
                        isVLM: true,
                        engineV2Bridge: bridge)
                ]
            })
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [.init(
                role: .user,
                content: .parts([
                    .text("describe"),
                    .imageURL("data:image/png;base64,AA=="),
                ]))],
            tools: [.init(function: .init(name: "calculate"))],
            toolChoice: .mode(.none))

        // `none` hides the tools from the prompt and is enforced after
        // generation, so the media path constrains nothing and must admit it.
        // The request gets far enough to decode the (deliberately truncated)
        // PNG payload, which is exactly the step past the tool-choice guard.
        do {
            _ = try await providerEngine.streamChatCompletion(request: request)
            Issue.record("expected the stub media payload to fail decoding")
        } catch let error as MediaIngest.MediaError {
            #expect(error.description == "failed to decode image data into a CIImage")
        }
    }

    @Test("coordinator path threads cacheScope and logprobs plumbing into the bridge")
    func coordinatorPathThreadsSaltAndLogprobs() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(
                text: "Hello", tokens: [10],
                logprobs: [CBv2TokenLogprob(token: 10, logprob: -0.25)]),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            },
            cacheScope: "tenant-hash",
            engineV2Logprobs: EngineV2LogprobsPlumbing(topLogprobs: 3)
        )
        let stream = try await providerEngine.streamChatCompletion(request: makeOpenAIRequest())
        let events = try await recordServerStream(stream)
        #expect(engine.submitted.count == 1)
        // TB-007: the tenant scope rode through as the per-request cache
        // salt (inert — production builds the v2 engine with the prefix
        // cache off).
        #expect(engine.submitted[0].cacheSalt == "tenant-hash")
        // The logprobs plumbing flipped the sampling translation on.
        #expect(engine.submitted[0].sampling.topLogprobs == 3)
        // Metadata is in the same ordered stream as visible content.
        let entries = events.flatMap { event -> [SSETokenLogprob] in
            if case .logprobs(let captured) = event { return captured }
            return []
        }
        #expect(entries.count == 1)
        #expect(entries[0].token == "t10")
        #expect(entries[0].logprob == -0.25)
    }

    @Test("coordinator path threads sealed-body logit_bias and seed into the engine")
    func coordinatorPathThreadsSamplingOverrides() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "Hello", tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            },
            // The shape `ProviderLoop.extractSamplingOverrides` produces from
            // a sealed body carrying {"logit_bias":{"7":-100,"junk":1},"seed":42}.
            engineV2Sampling: EngineV2SamplingOverrides(
                logitBias: ["7": -100, "junk": 1], seed: 42)
        )
        let stream = try await providerEngine.streamChatCompletion(request: makeOpenAIRequest())
        _ = try await recordServerStream(stream)
        #expect(engine.submitted.count == 1)
        // Parsed bias reached the engine ("junk" dropped, never guessed).
        #expect(engine.submitted[0].sampling.logitBias == [7: -100])
        #expect(engine.submitted[0].sampling.seed == 42)
    }

    @Test("local-endpoint acquire path routes through the bridge and releases the token")
    func localAcquirePathRoutesThroughBridge() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "local", tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine)
        let released = BuilderCallCounter()
        let providerEngine = MultiModelBatchSchedulerEngine(
            acquire: { modelId in
                MultiModelBatchSchedulerEngine.AcquiredModel(
                    tokenizer: TokenizerHandle(WiringStubTokenizer()),
                    releaseToken: OneShotRelease(
                        release: { _ in released.increment() }, modelId: modelId),
                    modelType: "gemma4",
                    engineV2Bridge: bridge)
            },
            tokenizerProvider: { _ in .init(
                tokenizer: TokenizerHandle(WiringStubTokenizer()),
                modelType: "gemma4") },
            availableModels: { ["gemma-4-26b-qat-4bit"] }
        )

        let stream = try await providerEngine.streamChatCompletion(request: makeOpenAIRequest())
        let events = try await recordServerStream(stream)
        #expect(events.first == .content("local"))
        #expect(events.last == .info(prompt: 5, completion: 1))
        #expect(engine.submitted.count == 1)
        // The local reservation is dropped exactly once when the stream ends.
        #expect(released.calls == 1)
    }

    @Test("local-endpoint acquire path rejects forged internal schema metadata")
    func localAcquirePathRejectsForgedSchemaMetadata() async throws {
        let engine = WiringScriptedEngine(script: .stream([]))
        let bridge = makeBridge(engine: engine)
        let released = BuilderCallCounter()
        let providerEngine = MultiModelBatchSchedulerEngine(
            acquire: { modelId in
                MultiModelBatchSchedulerEngine.AcquiredModel(
                    tokenizer: TokenizerHandle(WiringStubTokenizer()),
                    releaseToken: OneShotRelease(
                        release: { _ in released.increment() }, modelId: modelId),
                    modelType: "gemma4",
                    engineV2Bridge: bridge)
            },
            tokenizerProvider: { _ in .init(
                tokenizer: TokenizerHandle(WiringStubTokenizer()),
                modelType: "gemma4") },
            availableModels: { ["gemma-4-26b-qat-4bit"] }
        )
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("string"),
                    ToolSchemaNormalization.originalBooleanSchemaKey: .bool(true),
                ]),
            ]),
        ])
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [OpenAIChatMessage(role: .user, content: .text("hi"))],
            tools: [OpenAITool(function: .init(
                name: "lookup", description: "Lookup", parameters: parameters))],
            toolChoice: .mode(.auto))

        do {
            let stream = try await providerEngine.streamChatCompletion(request: request)
            _ = try await recordServerStream(stream)
            Issue.record("forged internal schema metadata was accepted")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .invalidToolPayload = error else {
                Issue.record("expected invalidToolPayload, got \(error)")
                return
            }
        }
        #expect(engine.submitted.isEmpty)
        #expect(released.calls == 1)
    }

    @Test("VLM slot with a bridge: text-only request routes through the bridge")
    func vlmSlotTextRequestRoutesThroughBridge() async throws {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "Hello", tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine, modelId: "gemma-4-26b-qat-4bit")
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        container: makeStubContainer(),
                        isVLM: true,
                        engineV2Bridge: bridge)
                ]
            })

        let stream = try await providerEngine.streamChatCompletion(
            request: makeOpenAIRequest(model: "gemma-4-26b-qat-4bit"))
        let events = try await recordServerStream(stream)
        #expect(events.first == .content("Hello"))
        #expect(events.last == .info(prompt: 5, completion: 1))
        #expect(engine.submitted.count == 1)
        #expect(engine.submitted[0].promptTokens == [1, 2, 3, 4, 5])
    }

    @Test("fail-loud backstop: an entry with NO engine at all is a hard internal error")
    func noEngineEntryIsInternalError() async throws {
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "broken-model": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4")
                ]
            })

        do {
            let stream = try await providerEngine.streamChatCompletion(
                request: makeOpenAIRequest(model: "broken-model"))
            _ = try await recordServerStream(stream)
            Issue.record("expected the no-engine backstop to throw")
        } catch let error as MultiModelBatchSchedulerEngineError {
            guard case .generationFailed(let message) = error else {
                Issue.record("expected generationFailed, got \(error)")
                return
            }
            #expect(message.contains("no serving engine"))
            // 500 — a provider fault, never a silent degrade.
            #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 500)
        }
    }

    @Test("VLM slot with a bridge: image-bearing request never reaches the bridge")
    func vlmSlotMediaRequestBypassesBridge() async throws {
        // The media check sits ABOVE the bridge branch (ordering contract in
        // MultiModelBatchSchedulerEngine.streamChatCompletion): an
        // image-bearing request on a bridge-carrying VLM slot must take the
        // media path — here it fails inside that path (stub container /
        // throwing processor), which is exactly the proof: the scripted v2
        // engine must never see a TEXT-path submission.
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: "must-not-appear", tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine, modelId: "gemma-4-26b-qat-4bit")
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        container: makeStubContainer(),
                        isVLM: true,
                        engineV2Bridge: bridge)
                ]
            })

        // A real, round-trip-verified 1x1 PNG so hasMedia + media validation
        // both engage (same fixture as MediaIngestTests).
        let tinyPNG =
            "data:image/png;base64,"
            + "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAAAXNSR0IArs4c6QAAAERl"
            + "WElmTU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKACAAQAAAAB"
            + "AAAAAaADAAQAAAABAAAAAQAAAAD5Ip3+AAAADElEQVQIHWP4z8AAAAMBAQBb2/lEAAAA"
            + "AElFTkSuQmCC"
        let mediaRequest = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [
                OpenAIChatMessage(
                    role: .user,
                    content: .parts([
                        .text("what is this?"),
                        .imageURL(tinyPNG),
                    ]))
            ]
        )

        // The vision path errors on the stub fixtures (throwing processor) —
        // either shape proves the routing; what must NOT happen is a silent
        // success through the bridge's TEXT path.
        do {
            let stream = try await providerEngine.streamChatCompletion(request: mediaRequest)
            _ = try await recordServerStream(stream)
            Issue.record("media request unexpectedly succeeded on stub fixtures")
        } catch {
            // expected: media path surfaced its failure
        }
        // The v2 vision seam MAY have attempted a multimodal submission
        // (production plumbing); what it must never do is serve the request
        // through the TEXT tokenization path. With the throwing stub
        // processor nothing was ever submitted at all.
        #expect(engine.submitted.isEmpty)
    }

    @Test("cancelling the consumer cancels the engine-minted v2 request id")
    func cancellationPropagatesToBridge() async throws {
        let engine = WiringScriptedEngine(script: .manual)
        let bridge = makeBridge(engine: engine)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [
                    "gemma-4-26b-qat-4bit": .init(
                        tokenizer: TokenizerHandle(WiringStubTokenizer()),
                        modelType: "gemma4",
                        engineV2Bridge: bridge)
                ]
            })

        let stream = try await providerEngine.streamChatCompletion(request: makeOpenAIRequest())
        let consumer = Task {
            for try await _ in stream {}
        }
        // Wait until the request reaches the engine, then cancel the consumer.
        for _ in 0..<200 where engine.submitted.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(engine.submitted.count == 1)
        consumer.cancel()
        _ = try? await consumer.value

        // Task cancellation propagates: outer stream → engine wrapper
        // (cancelUpstream → bridge.cancel) and/or the bridge stream's own
        // onTermination — either way the ENGINE-minted id gets cancelled.
        for _ in 0..<200 where engine.cancelled.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(engine.cancelled.first == engine.submitted.first?.id)
    }
}

// MARK: - Runtime guards (capacity + cancellation)

/// These tests drive the REAL `updateAggregateCapacity` / `unloadModel`
/// paths, which read MLX GPU counters — so the mlx.metallib must be
/// colocated with the test runner. CI uses the canonical source builder and
/// stages its result under `.build`; locally run
/// `./scripts/fetch-metallib.sh debug` once. Mirrors the `LiveInferenceFixtures` pattern.
@Suite("EngineV2 production wiring: runtime guards", .serialized)
struct EngineV2RuntimeGuardTests {

    init() {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    @Test("capacity + cancellation never consult the runtime without slots")
    func emptySlotsSkipRuntime() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        await loop.setEngineV2RuntimeForTesting(runtime)

        #expect(await loop.hasEngineV2SlotsForTesting() == false)
        await loop.updateAggregateCapacity()
        await loop.handleCancellation(requestId: "req-none", receivedFromCoordinator: false)
        #expect(await runtime.consultCount == 0)
    }

    @Test("capacity summary is the ONLY slot source; v2 slot folds into the heartbeat")
    func capacityUsesOnlyTheRuntimeSummary() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let engine = WiringScriptedEngine(script: .manual)
        let bridge = makeBridge(engine: engine)
        await loop.setEngineV2RuntimeForTesting(runtime)
        await runtime.register(modelId: "gemma-4-26b-qat-4bit", bridge: bridge)
        await loop.installModelSlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridge,
            modelType: "gemma4"
        )

        #expect(await loop.hasEngineV2SlotsForTesting())
        await loop.updateAggregateCapacity()
        #expect(await runtime.consultCount == 1)
        let capacity = await loop.backendCapacityForTesting()
        let v2Slot = capacity?.slots.first { $0.model == "gemma-4-26b-qat-4bit" }
        #expect(v2Slot != nil)
        // Exactly one heartbeat slot exists — the bridge's. No legacy fold
        // can double-report a model's capacity anymore.
        #expect(capacity?.slots.count == 1)
    }

    @Test("the daemon state file carries each slot's resolved KV backend and MTP posture")
    func daemonStateCarriesSlotPosture() async throws {
        // §16.5: `darkbloom status` / `doctor` read the state file, not the
        // live engine. If the resolved backend never reaches that file the
        // operator cannot answer "is this box on paged?" at all.
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        await loop.setEngineV2RuntimeForTesting(runtime)

        let pagedBridge = makeBridge(
            engine: WiringScriptedEngine(script: .manual),
            modelId: "gemma-4-26b-qat-4bit",
            kvBackendKind: .paged)
        // `.zero` disables the posture sampler; this test is about the state
        // file, not the telemetry producer.
        await pagedBridge.configureMTPStatus(
            MTPActivationStatus(
                configured: true, active: true, reason: nil, source: nil, revision: nil,
                artifactBytes: 0, assistantBytes: 0),
            metricsInterval: .zero)
        let contiguousBridge = makeBridge(
            engine: WiringScriptedEngine(script: .manual),
            modelId: "gpt-oss-20b",
            kvBackendKind: .contiguous)

        for (modelId, bridge) in [
            ("gemma-4-26b-qat-4bit", pagedBridge), ("gpt-oss-20b", contiguousBridge),
        ] {
            await runtime.register(modelId: modelId, bridge: bridge)
            await loop.installModelSlotForTesting(
                modelId: modelId,
                container: makeStubContainer(),
                tokenizer: TokenizerHandle(WiringStubTokenizer()),
                engineV2: bridge,
                modelType: "gemma4")
        }

        await loop.updateAggregateCapacity()
        await loop.refreshLiveSlotPostures()
        let slots = try #require(await loop.currentDaemonState().slots)
        try #require(slots.map(\.model) == ["gemma-4-26b-qat-4bit", "gpt-oss-20b"])
        #expect(slots[0].kvBackend == "paged")
        #expect(slots[1].kvBackend == "contiguous")
        // A scripted engine is not a concrete EngineV2 and reports no MTP
        // metrics, so a configured-and-activated slot resolves to
        // enabled-but-not-producing. That is precisely the distinction the
        // operator surface exists to make: enabled != producing drafts, and
        // the reason must always be named.
        #expect(slots[0].mtpEnabled == true)
        #expect(slots[0].mtpActive == false)
        #expect(slots[0].mtpInactiveReason == MTPFallbackReason.engineInactive.rawValue)
        #expect(slots[1].mtpEnabled == false)
        #expect(slots.allSatisfy { $0.loadError == nil })
    }

    @Test("a refused explicit paged load reaches the state file as a non-serving slot")
    func daemonStateCarriesRefusedPagedLoad() async throws {
        // An explicit paged request that cannot be built REFUSES, so no
        // engine and no live slot survives. `recordModelLoadError` writes
        // the state file immediately, and the join turns that record into a
        // slot entry rather than leaving doctor to guess from absence.
        // `recordModelLoadError` writes the REAL state file, so redirect it
        // through the per-loop seam (a process-global DARKBLOOM_STATE_FILE
        // setenv would race concurrently running suites' daemon-state
        // writes into this file) — then read the bytes back, which is the
        // actual contract: the CLI decodes this file, it does not call
        // into the daemon.
        let stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dstate-refused-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: stateURL) }

        let loop = try makeWiringLoop(kvBackend: "paged")
        await loop.setDaemonStateFileForTesting(stateURL)
        await loop.recordModelLoadError(
            model: "gemma-4-26b-qat-4bit",
            message: "Model 'gemma-4-26b-qat-4bit' loaded but its v2 engine construction "
                + "failed: engine_v2: paged KV backend explicitly requested but unavailable "
                + "— kernel preflight failed — unloaded")

        let slots = try #require(DaemonStateFile.read(from: stateURL)?.slots)
        #expect(slots.count == 1)
        #expect(slots[0].model == "gemma-4-26b-qat-4bit")
        #expect(slots[0].kvBackend == nil, "no engine was built; naming a backend would be a lie")
        #expect(slots[0].kvBackendRequested == "paged")
        #expect(slots[0].loadError?.contains("explicitly requested but unavailable") == true)
    }

    @Test("model_load_time_ms rides the slot after recordModelLoadTime")
    func modelLoadTimeRidesTheSlot() async throws {
        let engine = WiringScriptedEngine(script: .manual)
        let bridge = makeBridge(engine: engine)
        await bridge.recordModelLoadTime(ms: 12_345)
        let slot = await bridge.backendSlotCapacity()
        #expect(slot.modelLoadTimeMs == 12_345)
    }

    @Test("cancellation fans out through the runtime to the owning bridge")
    func cancellationFansOutToBridge() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let engine = WiringScriptedEngine(script: .manual)
        let bridge = makeBridge(engine: engine)
        await loop.setEngineV2RuntimeForTesting(runtime)
        await runtime.register(modelId: "gemma-4-26b-qat-4bit", bridge: bridge)
        await loop.installModelSlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridge,
            modelType: "gemma4"
        )

        // Submit under the coordinator request-id (held open by the manual
        // script) so the runtime fan-out has an owner to find.
        let stream = await bridge.submit(
            request: ChatCompletionRequest(
                model: "gemma-4-26b-qat-4bit",
                messages: [ChatMessage(role: "user", content: "hi")]),
            requestId: "req-coord-1")
        let engineId = await bridge._testEngineRequestId(for: "req-coord-1")

        await loop.handleCancellation(requestId: "req-coord-1", receivedFromCoordinator: false)
        #expect(await runtime.consultCount >= 1)
        #expect(engine.cancelled.first == engineId)
        withExtendedLifetime(stream) {}
    }

    @Test("unloading a v2 slot unregisters the bridge and drains the engine")
    func unloadRetiresBridge() async throws {
        let loop = try makeWiringLoop()
        let runtime = EngineV2Runtime()
        let engine = WiringScriptedEngine(script: .manual)
        let bridge = makeBridge(engine: engine)
        await loop.setEngineV2RuntimeForTesting(runtime)
        await runtime.register(modelId: "gemma-4-26b-qat-4bit", bridge: bridge)
        await loop.installModelSlotForTesting(
            modelId: "gemma-4-26b-qat-4bit",
            container: makeStubContainer(),
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            engineV2: bridge,
            modelType: "gemma4"
        )

        await loop.unloadModel("gemma-4-26b-qat-4bit")
        #expect(await runtime.bridge(forModel: "gemma-4-26b-qat-4bit") == nil)
        #expect(engine.shutdownCalls == 1)
        #expect(await loop.hasEngineV2SlotsForTesting() == false)
    }
}

// MARK: - KV-backend degrade → heartbeat

/// The KV-backend degrade is DELIBERATE and unchanged by these tests; what
/// they pin is that it stops being SILENT. The path under test is the real
/// one, end to end inside the provider: `ProductionBuild.kvBackendFallbackReason`
/// → `EngineV2Factory.makeBridge` → `EngineV2Bridge` → `backendSlotCapacity()`
/// → `BackendSlotCapacity.kv_backend_fallback_reason` on the heartbeat wire.
///
/// It rides the HEARTBEAT, not the telemetry-event sink, on purpose: the
/// once-per-construction `engine_v2_kv_backend` event is best-effort and
/// droppable, so a fleet that misses it books a degraded slot as a
/// deliberately-contiguous one for the life of the slot.
@Suite("EngineV2 production wiring: KV-backend degrade is visible on the heartbeat")
struct EngineV2KVBackendFallbackHeartbeatTests {

    private func heartbeatSlot(
        kind: EngineV2KVBackendKind,
        fallbackReason: String?
    ) async throws -> BackendSlotCapacity {
        let bridge = try EngineV2Factory.makeBridge(
            modelId: "gemma-4-26b-qat-4bit",
            tokenizer: TokenizerHandle(WiringStubTokenizer()),
            eosTokenIds: [2],
            makeEngine: {
                EngineV2Factory.ProductionBuild(
                    engine: WiringScriptedEngine(script: .manual),
                    fixedRequestBytes: 0,
                    kvBackendKind: kind,
                    kvBackendFallbackReason: fallbackReason)
            })
        return await bridge.backendSlotCapacity()
    }

    @Test("a degraded slot reports the reason on EVERY heartbeat")
    func degradedSlotReportsTheReason() async throws {
        let slot = try await heartbeatSlot(
            kind: .contiguous,
            fallbackReason: "kernel_preflight: paged kernels unavailable")
        // The resolved kind is contiguous — the degrade really happened and
        // the slot really serves contiguous. That is exactly why the kind
        // alone cannot carry the signal.
        #expect(slot.kvBackend == "contiguous")
        #expect(slot.kvBackendFallbackReason == "kernel_preflight: paged kernels unavailable")

        // …and it survives the wire, where the coordinator reads it.
        let encoded = try JSONEncoder().encode(slot)
        let decoded = try JSONDecoder().decode(BackendSlotCapacity.self, from: encoded)
        #expect(decoded.kvBackendFallbackReason == slot.kvBackendFallbackReason)
    }

    @Test("a slot that did NOT degrade omits the field entirely")
    func cleanSlotOmitsTheField() async throws {
        // Same resolved kind as the degraded slot above — an operator who
        // configured contiguous. This half matters as much as the other: a
        // field that is always present is not a signal.
        let chosen = try await heartbeatSlot(kind: .contiguous, fallbackReason: nil)
        #expect(chosen.kvBackend == "contiguous")
        #expect(chosen.kvBackendFallbackReason == nil)
        let chosenJSON = try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(chosen)) as? [String: Any]
        #expect(chosenJSON?["kv_backend_fallback_reason"] == nil)

        // A paged slot that got what it asked for is likewise silent.
        let paged = try await heartbeatSlot(kind: .paged, fallbackReason: nil)
        #expect(paged.kvBackend == "paged")
        #expect(paged.kvBackendFallbackReason == nil)
    }

    @Test("the kill switch degrade is reported, not hidden")
    func killSwitchDegradeIsReported() async throws {
        // `DARKBLOOM_CBV2_PAGED_KV=0` on a paged-configured fleet is a
        // deliberate rollback, and the fleet still has to SEE that the slot it
        // is measuring is not the backend it configured.
        let slot = try await heartbeatSlot(kind: .contiguous, fallbackReason: "kill_switch")
        #expect(slot.kvBackendFallbackReason == "kill_switch")
    }

    @Test("an over-long reason is clamped, keeping the class the fleet groups on")
    func longReasonIsClamped() async throws {
        // The reasons interpolate arbitrary MLX/Metal error text and this
        // rides every heartbeat of every slot, unlike the once-per-load event.
        let cap = EngineV2Bridge.maxHeartbeatFallbackReasonLength
        let long = "ineligible: " + String(repeating: "x", count: cap * 4)
        let slot = try await heartbeatSlot(kind: .contiguous, fallbackReason: long)
        let reported = try #require(slot.kvBackendFallbackReason)
        #expect(reported.count == cap)
        // Truncated from the TAIL, so the leading class survives.
        #expect(reported.hasPrefix("ineligible:"))

        // The clamp must not turn "no degrade" into an empty-string degrade.
        #expect(EngineV2Bridge.heartbeatFallbackReason(nil) == nil)
    }
}

@Suite("Prefill deadline and FCFS production configuration")
struct PrefillDeadlineProductionConfigTests {
    @Test("deadline mode exhaustively resolves config authority and environment inheritance")
    func deadlineModeUsesSourceAwarePrecedence() {
        let configuredCases: [(name: String, value: PrefillDeadlineMode?)] = [
            ("absent", nil),
            ("enforce", .enforce),
            ("off", .off),
        ]
        let environmentCases: [(name: String, value: String?)] = [
            ("missing", nil),
            ("off", "off"),
            ("enforce", "enforce"),
            ("malformed", "garbage"),
            ("empty", ""),
        ]
        for configuredCase in configuredCases {
            for environmentCase in environmentCases {
                let environment = environmentCase.value.map {
                    [PrefillDeadlineMode.environmentKey: $0]
                } ?? [:]
                let expected: PrefillDeadlineMode =
                    configuredCase.value
                    ?? (environmentCase.value == "off" ? .off : .enforce)
                #expect(
                    PrefillDeadlineMode.resolve(
                        configured: configuredCase.value,
                        environment: environment) == expected,
                    "configured=\(configuredCase.name), env=\(environmentCase.name)")
            }
        }
    }

    @Test("production bridge carries mode and scheduler projection compatibility")
    func productionBridgeResolvesDeadlineEnvironment() async throws {
        let configuredCases: [PrefillDeadlineMode?] = [
            nil, .enforce, .off,
        ]
        let environmentCases: [String?] = [
            nil, "off", "enforce", "invalid", "",
        ]

        for configuredMode in configuredCases {
            for environmentValue in environmentCases {
                let environment = environmentValue.map {
                    [PrefillDeadlineMode.environmentKey: $0]
                } ?? [:]
                let expectedMode =
                    configuredMode
                    ?? (environmentValue == "off"
                        ? PrefillDeadlineMode.off : .enforce)
                let bridge = try EngineV2Factory.makeBridge(
                    modelId: "deadline-mode-wiring",
                    tokenizer: TokenizerHandle(WiringStubTokenizer()),
                    eosTokenIds: [2],
                    prefillDeadlineMode: configuredMode,
                    runtimePolicyEnvironment: environment,
                    makeEngine: {
                        EngineV2Factory.ProductionBuild(
                            engine: WiringScriptedEngine(script: .manual),
                            fixedRequestBytes: 0,
                            kvBackendKind: .contiguous,
                            kvBackendFallbackReason: nil)
                    })
                #expect(await bridge.prefillDeadlineMode == expectedMode)
                #expect(await bridge.prefillDeadlineProjectionEnabled)
                await bridge.shutdown()
            }
        }

        for cap in ["0", "2"] {
            let bridge = try EngineV2Factory.makeBridge(
                modelId: "deadline-cap-wiring",
                tokenizer: TokenizerHandle(WiringStubTokenizer()),
                eosTokenIds: [2],
                prefillDeadlineMode: .enforce,
                runtimePolicyEnvironment: [
                    EngineV2Factory.maxPartialPrefillsKey: cap
                ],
                makeEngine: {
                    EngineV2Factory.ProductionBuild(
                        engine: WiringScriptedEngine(script: .manual),
                        fixedRequestBytes: 0,
                        kvBackendKind: .contiguous,
                        kvBackendFallbackReason: nil)
                })
            #expect(await bridge.prefillDeadlineMode == .enforce)
            #expect(!(await bridge.prefillDeadlineProjectionEnabled))
            await bridge.shutdown()
        }
    }

    @Test("partial-prefill cap defaults to one with zero as rollback")
    func partialPrefillCapDefaultsToOne() {
        #expect(EngineV2Factory.defaultMaxConcurrentPartialPrefills == 1)
        #expect(EngineV2Factory.maxConcurrentPartialPrefills(environment: [:]) == 1)
        #expect(
            EngineV2Factory.productionSchedulerConfig(
                maxConcurrentRequests: 8,
                environment: [:]
            ).maxConcurrentPartialPrefills == 1)
        #expect(
            EngineV2Factory.maxConcurrentPartialPrefills(
                environment: [EngineV2Factory.maxPartialPrefillsKey: "0"]) == nil)
        #expect(
            EngineV2Factory.productionSchedulerConfig(
                maxConcurrentRequests: 8,
                environment: [EngineV2Factory.maxPartialPrefillsKey: "0"]
            ).maxConcurrentPartialPrefills == nil)
        #expect(
            EngineV2Factory.maxConcurrentPartialPrefills(
                environment: [EngineV2Factory.maxPartialPrefillsKey: "3"]) == 3)
        for unlimited in ["-1", "off", ""] {
            #expect(
                EngineV2Factory.maxConcurrentPartialPrefills(
                    environment: [
                        EngineV2Factory.maxPartialPrefillsKey: unlimited
                    ]) == nil,
                "\(unlimited) should preserve unlimited partial prefills")
        }
    }

    @Test("cap zero disables forecast compatibility without rewriting deadline mode")
    func capZeroDisablesForecastCompatibility() {
        let fcfsRollback = [
            EngineV2Factory.maxPartialPrefillsKey: "0"
        ]
        #expect(
            EngineV2Factory.maxConcurrentPartialPrefills(environment: fcfsRollback) == nil)
        #expect(PrefillDeadlineMode.resolve(environment: fcfsRollback) == .enforce)
        #expect(
            !EngineV2Factory.prefillDeadlineProjectionSupported(
                environment: fcfsRollback))

        let deadlineRollback = [
            PrefillDeadlineMode.environmentKey: "off"
        ]
        #expect(
            EngineV2Factory.maxConcurrentPartialPrefills(environment: deadlineRollback) == 1)
        #expect(PrefillDeadlineMode.resolve(environment: deadlineRollback) == .off)
        #expect(
            EngineV2Factory.prefillDeadlineProjectionSupported(
                environment: deadlineRollback))
    }

    @Test("projection bypass diagnostic uses the configured mode")
    func projectionBypassDiagnosticUsesConfiguredMode() {
        let unsupportedWithStaleEnforce = [
            PrefillDeadlineMode.environmentKey: "enforce",
            EngineV2Factory.maxPartialPrefillsKey: "0",
        ]
        #expect(
            !EngineV2SlotFactory.shouldLogPrefillDeadlineProjectionBypass(
                configuredMode: .off,
                environment: unsupportedWithStaleEnforce))
        #expect(
            EngineV2SlotFactory.shouldLogPrefillDeadlineProjectionBypass(
                configuredMode: .enforce,
                environment: unsupportedWithStaleEnforce))
        #expect(
            !EngineV2SlotFactory.shouldLogPrefillDeadlineProjectionBypass(
                configuredMode: .enforce,
                environment: [:]))
        let unsupportedWithLegacyOff = [
            PrefillDeadlineMode.environmentKey: "off",
            EngineV2Factory.maxPartialPrefillsKey: "0",
        ]
        #expect(
            !EngineV2SlotFactory.shouldLogPrefillDeadlineProjectionBypass(
                configuredMode: nil,
                environment: unsupportedWithLegacyOff))
        #expect(
            EngineV2SlotFactory.shouldLogPrefillDeadlineProjectionBypass(
                configuredMode: .enforce,
                environment: unsupportedWithLegacyOff))
    }
}

// MARK: - Inkling 2 thinking off: answering at once

/// Thinking-off requests with no tools open a text answer by default. With
/// automatic tool choice, only an explicit tools-prefill opt-in opens text.
@Suite("EngineV2 production wiring: Inkling 2 answering at once")
struct EngineV2InklingAnswerPrefillWiringTests {
    static let model = Inkling2ModelIdentity.upstreamModelID
    static let openAnswer = [200_001, 200_004]
    static let tools = #"[{"type":"function","function":{"name":"get_weather","#
        + #""parameters":{"type":"object","properties":{"city":{"type":"string"}}}}}]"#

    private static func tokenizer() -> TokenizerHandle {
        TokenizerHandle(WiringStubTokenizer(
            specialTokenIds: ["<|message_model|>": 200_001, "<|content_text|>": 200_004]))
    }

    /// A body for the registered model, which the scheduler looks up by name.
    private static func request(_ extra: String) throws -> OpenAIChatCompletionRequest {
        let body = Data((#"{"model":""# + model + #"","messages":[{"role":"user","content":"hi"}]"#
            + extra + "}").utf8)
        return try ProviderLoop.decodeOpenAIRequest(body, modelType: Inkling2ModelIdentity.modelType)
    }

    /// Submits `request` once, with the coordinator's hint (`hint`) under this
    /// Mac's override (`local`), and returns the submitted prompt and the
    /// content the client received.
    private static func run(_ request: OpenAIChatCompletionRequest, hint: Bool,
                            local: Inkling2AnswerPrefill.Override = .followsHint,
                            tools: Inkling2AnswerPrefill.Override = .followsHint, reply: String)
        async throws -> (prompt: [Int], content: String)
    {
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: reply, tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 7, completionTokens: 1)),
        ]))
        let bridge = makeBridge(engine: engine, modelId: model)
        let providerEngine = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [Self.model: .init(tokenizer: Self.tokenizer(), modelType: Inkling2ModelIdentity.modelType,
                                   engineV2Bridge: bridge)]
            },
            templateControls: ChatTemplateControls().servingCoordinatorRequest(
                planned: false, gemmaPromptContract: nil, answerPrefill: hint))
        let events = try await Inkling2AnswerPrefill.$localOverride.withValue(local) {
            try await Inkling2AnswerPrefill.$localToolsOverride.withValue(tools) {
                try await recordServerStream(try await providerEngine.streamChatCompletion(request: request))
            }
        }
        var content = ""
        for event in events {
            switch event {
            case .parsed(let parsed): content += parsed.content
            case .content(let text): content += text
            default: break
            }
        }
        return (engine.submitted.last?.promptTokens ?? [], content)
    }

    @Test("thinking off, no tools, hinted: the prompt ends with the open answer message; the reply is content")
    func thinkingOffWithoutToolsAnswersAtOnce() async throws {
        let thinkingOff = try Self.request(#","reasoning":{"enabled":false}"#)
        let reply = "Paris.<|end_message|><|content_model_end_sampling|>"
        let asBefore = "<|message_model|><|content_text|>" + reply
        // No hint: the prompt as before, with the reply read from the boundary.
        let before = try await Self.run(thinkingOff, hint: false, reply: asBefore)
        #expect(!before.prompt.isEmpty)
        #expect(Array(before.prompt.suffix(2)) != Self.openAnswer)
        #expect(before.content == "Paris.")
        // The coordinator's hint, followed by default.
        let prefilled = try await Self.run(thinkingOff, hint: true, reply: reply)
        #expect(prefilled.prompt == before.prompt + Self.openAnswer)
        #expect(prefilled.content == "Paris.")
        // This Mac's override wins either way.
        let refused = try await Self.run(thinkingOff, hint: true, local: .off, reply: asBefore)
        #expect(refused.prompt == before.prompt)
        #expect(refused.content == "Paris.")
        let forced = try await Self.run(thinkingOff, hint: false, local: .on, reply: reply)
        #expect(forced.prompt == before.prompt + Self.openAnswer)
        #expect(forced.content == "Paris.")
    }

    @Test("thinking off, no tools, NO hint, the switch unset: answers at once by default")
    func thinkingOffWithoutToolsAnswersAtOnceByDefault() async throws {
        let thinkingOff = try Self.request(#","reasoning":{"enabled":false}"#)
        let reply = "Paris.<|end_message|><|content_model_end_sampling|>"
        let asBefore = "<|message_model|><|content_text|>" + reply
        let before = try await Self.run(thinkingOff, hint: false, local: .off, reply: asBefore)
        // The switch as an empty environment reads it: the shipped default.
        let unset = Inkling2AnswerPrefill.override(environment: [:])
        #expect(unset == .on)
        // No coordinator hint: the prompt still ends with the open answer
        // message (the condition that sets the profile's answer_prefill_applied),
        // and the first decoded token is already answer content.
        let byDefault = try await Self.run(thinkingOff, hint: false, local: unset, reply: reply)
        #expect(byDefault.prompt == before.prompt + Self.openAnswer)
        #expect(byDefault.content == "Paris.")
    }

    @Test("thinking on, or tools with the tools switch off: the prompt is unchanged")
    func thinkingOnAndToolsSwitchedOffAreUnchanged() async throws {
        let reply = "<|message_model|><|content_text|>Paris.<|end_message|><|content_model_end_sampling|>"
        for (extra, tools) in [(#","reasoning":{"enabled":false},"tools":"# + Self.tools, Inkling2AnswerPrefill.Override.off),
                               (#","reasoning":{"enabled":true}"#, .on)] as [(String, Inkling2AnswerPrefill.Override)] {
            let request = try Self.request(extra)
            let off = try await Self.run(request, hint: false, reply: reply)
            let on = try await Self.run(request, hint: true, local: .on, tools: tools, reply: reply)
            #expect(on.prompt == off.prompt, "\(extra)")
            #expect(Array(on.prompt.suffix(2)) != Self.openAnswer, "\(extra)")
            #expect(on.content == "Paris.", "\(extra)")
        }
    }

    @Test func nativeAutoToolReplyWithholdsThoughtAndEmitsTheDeclaredCall() async throws {
        let thought = "<|message_model|><|content_thinking|>Check the forecast.<|end_message|>"
        let call = #"<|message_model|>get_weather<|content_invoke_tool_json|>{"name":"get_weather","args":{"city":"Paris"}}<|end_message|><|content_model_end_sampling|>"#
        let engine = WiringScriptedEngine(script: .stream([
            .delta(text: thought, tokens: [10], logprobs: nil),
            .delta(text: call, tokens: [11], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 7, completionTokens: 2)),
        ]))
        let bridge = makeBridge(engine: engine, modelId: Self.model)
        let providerEngine = MultiModelBatchSchedulerEngine(registryProvider: { @Sendable in
            [Self.model: .init(tokenizer: Self.tokenizer(), modelType: Inkling2ModelIdentity.modelType,
                               engineV2Bridge: bridge)]
        })
        let request = try Self.request(#","stream":true,"reasoning":{"enabled":false},"tools":"# + Self.tools)
        let unset = Inkling2AnswerPrefill.override(environment: [:])
        let toolsUnset = Inkling2AnswerPrefill.override(environment: [:], key: Inkling2AnswerPrefill.toolsEnvironmentKey)
        let frames = try await Inkling2AnswerPrefill.$localOverride.withValue(unset) {
            try await Inkling2AnswerPrefill.$localToolsOverride.withValue(toolsUnset) {
                var frames: [String] = []
                for try await frame in try await MLXOpenAIService(engine: providerEngine)
                    .streamChatCompletionFrames(request: request) {
                    frames.append(frame)
                }
                return frames
            }
        }
        let chunks = frames.compactMap(ProviderLoop.parseStreamChunk)
        let calls = chunks.flatMap { $0.toolCallsDelta ?? [] }
        #expect(!frames.joined().contains("Check the forecast."))
        #expect(chunks.compactMap(\.contentDelta).joined().isEmpty)
        #expect(chunks.compactMap(\.finishReason) == ["tool_calls"])
        #expect(calls.compactMap { $0.function?.name } == ["get_weather"])
        let arguments = calls.compactMap { $0.function?.arguments }.joined()
        #expect(try JSONDecoder().decode([String: String].self, from: Data(arguments.utf8)) == ["city": "Paris"])
    }

    @Test("thinking off with auto tools starts at the catalog boundary unless the Mac opts into text prefill")
    func autoToolsKeepTheCatalogBoundaryByDefault() async throws {
        let request = try Self.request(#","reasoning":{"enabled":false},"tools":"# + Self.tools)
        let reply = "Paris.<|end_message|><|content_model_end_sampling|>"
        let asBefore = "<|message_model|><|content_text|>" + reply
        let before = try await Self.run(request, hint: false, local: .off, reply: asBefore)
        // Both switches as an empty environment reads them: the shipped defaults.
        let unset = Inkling2AnswerPrefill.override(environment: [:])
        let toolsUnset = Inkling2AnswerPrefill.override(environment: [:], key: Inkling2AnswerPrefill.toolsEnvironmentKey)
        #expect(unset == .on && toolsUnset == .off)
        for hint in [false, true] {
            let byDefault = try await Self.run(request, hint: hint, local: unset, tools: toolsUnset, reply: asBefore)
            #expect(byDefault.prompt == before.prompt)
            #expect(byDefault.content == "Paris.")
        }
        let optedIn = try await Self.run(request, hint: false, local: unset, tools: .on, reply: reply)
        #expect(optedIn.prompt == before.prompt + Self.openAnswer)
        #expect(optedIn.content == "Paris.")
    }
}

// MARK: - Inkling 2 thinking off: the optional thought ban reaches the engine

/// With `Inkling2ThinkingOffPolicy` switched on, a thinking-off Inkling 2
/// request submits with a −100 bias on the thought opener, on the coordinator
/// path (beside the sealed-body overrides) and the local API (beside the
/// request's own fields); switched off it submits exactly as before.
@Suite("EngineV2 production wiring: Inkling 2 thinking off")
struct EngineV2InklingThinkingOffWiringTests {
    static let model = "thinkingmachines/Inkling-2-Mini"
    static let opener = 200_010

    private static func tokenizer() -> TokenizerHandle {
        TokenizerHandle(WiringStubTokenizer(specialTokenIds: ["<|content_thinking|>": opener]))
    }

    private static func scriptedEngine() -> WiringScriptedEngine {
        WiringScriptedEngine(script: .stream([
            .delta(text: "<|message_model|><|content_text|>Hi<|end_message|>", tokens: [10], logprobs: nil),
            .finished(reason: .stop, usage: CBv2Usage(promptTokens: 5, completionTokens: 1)),
        ]))
    }

    private static func thinkingOffRequest(_ extra: String = "") throws -> OpenAIChatCompletionRequest {
        let body = Data((#"{"model":"thinkingmachines/Inkling-2-Mini","messages":[{"role":"user","content":"hi"}],"#
            + #""reasoning":{"enabled":false}"# + extra + "}").utf8)
        return try ProviderLoop.decodeOpenAIRequest(body, modelType: Inkling2ModelIdentity.modelType)
    }

    /// Submits `request` once and returns the engine's submitted sampling.
    private static func submittedSampling(
        _ providerEngine: MultiModelBatchSchedulerEngine, _ engine: WiringScriptedEngine,
        _ request: OpenAIChatCompletionRequest, switchedOn: Bool
    ) async throws -> CBv2SamplingParams? {
        try await Inkling2ThinkingOffPolicy.$switchedOn.withValue(switchedOn) {
            let stream = try await providerEngine.streamChatCompletion(request: request)
            _ = try? await recordServerStream(stream)
        }
        return engine.submitted.last?.sampling
    }

    @Test("coordinator path: the ban joins the sealed-body overrides")
    func coordinatorPathCarriesTheBan() async throws {
        for switchedOn in [true, false] {
            let engine = Self.scriptedEngine()
            let bridge = makeBridge(engine: engine, modelId: Self.model)
            let providerEngine = MultiModelBatchSchedulerEngine(
                registryProvider: { @Sendable in
                    [Self.model: .init(tokenizer: Self.tokenizer(), modelType: Inkling2ModelIdentity.modelType,
                                       engineV2Bridge: bridge)]
                },
                engineV2Sampling: EngineV2SamplingOverrides(logitBias: ["7": -1], seed: 42))
            let sampling = try await Self.submittedSampling(
                providerEngine, engine, try Self.thinkingOffRequest(), switchedOn: switchedOn)
            #expect(engine.submitted.count == 1)
            #expect(sampling?.logitBias == (switchedOn ? [7: -1, Self.opener: -100] : [7: -1]), "\(switchedOn)")
            #expect(sampling?.seed == 42)
        }
    }

    @Test("local API: the ban joins the request's own logit_bias and seed")
    func localAPICarriesTheBan() async throws {
        for switchedOn in [true, false] {
            let engine = Self.scriptedEngine()
            let bridge = makeBridge(engine: engine, modelId: Self.model)
            let providerEngine = MultiModelBatchSchedulerEngine(
                acquire: { modelId in
                    MultiModelBatchSchedulerEngine.AcquiredModel(
                        tokenizer: Self.tokenizer(),
                        releaseToken: OneShotRelease(release: { _ in }, modelId: modelId),
                        modelType: Inkling2ModelIdentity.modelType,
                        engineV2Bridge: bridge)
                },
                tokenizerProvider: { _ in
                    .init(tokenizer: Self.tokenizer(), modelType: Inkling2ModelIdentity.modelType)
                },
                availableModels: { [Self.model] })
            let sampling = try await Self.submittedSampling(
                providerEngine, engine, try Self.thinkingOffRequest(#","logit_bias":{"7":2.5},"seed":9"#),
                switchedOn: switchedOn)
            #expect(engine.submitted.count == 1)
            #expect(sampling?.logitBias == (switchedOn ? [7: 2.5, Self.opener: -100] : [7: 2.5]), "\(switchedOn)")
            #expect(sampling?.seed == 9)
        }
    }

    /// `darkbloom benchmark --runtime-no-thinking` measures what a client gets:
    /// the prompt and the sampling the engine receives from the server's path.
    @Test("the benchmark submits a thinking-off request as the server does", arguments: [true, false])
    func benchmarkMatchesTheServedRequest(switchedOn: Bool) async throws {
        let ids = ["<|message_model|>": 200_001, "<|content_text|>": 200_004, "<|content_thinking|>": 200_008]
        let tokenizer = TokenizerHandle(WiringStubTokenizer(specialTokenIds: ids))
        let local: Inkling2AnswerPrefill.Override = switchedOn ? .on : .off
        for (kwargs, thinks) in [(#","chat_template_kwargs":{"enable_thinking":false}"#, false), ("", true)] {
            let body = Data((#"{"model":"thinkingmachines/Inkling-2-Mini","temperature":0,"seed":3,"max_tokens":64,"#
                + #""logit_bias":{"0":0},"messages":[{"role":"user","content":"hi"}]"# + kwargs + "}").utf8)
            let engine = Self.scriptedEngine()
            let bridge = makeBridge(engine: engine, modelId: Self.model)
            let providerEngine = MultiModelBatchSchedulerEngine(
                registryProvider: { @Sendable in
                    [Self.model: .init(tokenizer: tokenizer, modelType: Inkling2ModelIdentity.modelType,
                                       engineV2Bridge: bridge)]
                },
                templateControls: ProviderLoop.extractChatTemplateControls(from: body))
            let request = try ProviderLoop.decodeOpenAIRequest(body, modelType: Inkling2ModelIdentity.modelType)
            let benchmark = try await Inkling2AnswerPrefill.$localOverride.withValue(local) {
                try await Inkling2ThinkingOffPolicy.$switchedOn.withValue(switchedOn) {
                    let stream = try await providerEngine.streamChatCompletion(request: request)
                    _ = try? await recordServerStream(stream)
                    return try EngineV2Factory.benchmarkPrompt(
                        body: body, tokenizer: tokenizer.inner, modelType: Inkling2ModelIdentity.modelType,
                        defaultDate: PromptRenderDate("2026-12-23")!)
                }
            }
            let served = try #require(engine.submitted.last)
            #expect(engine.submitted.count == 1)
            #expect(benchmark.tokens == served.promptTokens)
            #expect(benchmark.sampling.logitBias == served.sampling.logitBias)
            #expect(benchmark.sampling.seed == served.sampling.seed)
            #expect(benchmark.sampling.temperature == served.sampling.temperature)
            let answersAtOnce = switchedOn && !thinks
            #expect((benchmark.tokens.suffix(2) == [200_001, 200_004]) == answersAtOnce)
            #expect((benchmark.sampling.logitBias[200_008] == -100) == answersAtOnce)
        }
    }
}
