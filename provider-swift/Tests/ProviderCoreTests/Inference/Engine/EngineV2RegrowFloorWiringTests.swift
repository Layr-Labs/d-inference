// Copyright © 2026 Eigen Labs.
//
// The regrow keeps every survivor's floor, in both hosts (ProviderLoop and
// StandaloneServer). Residents are real EngineV2 instances over a contiguous
// backend (`ResliceFloorScenario.makeBridge`), so floors and serving width
// come from production code. No weights, requests or GPU work.

import Foundation
import MLXLMCommon
import MLXNN
import Testing

@testable import ProviderCore

private final class RegrowStubLanguageModel: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }
    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private struct RegrowStubProcessor: UserInputProcessor {
    struct Unsupported: Error {}
    func prepare(input: UserInput) async throws -> LMInput { throw Unsupported() }
}

private func makeRegrowContainer() -> ModelContainer {
    ModelContainer(context: ModelContext(
        configuration: ModelConfiguration(id: "test/regrow-floor"),
        model: RegrowStubLanguageModel(), processor: RegrowStubProcessor(),
        tokenizer: StubBridgeTokenizer()))
}

private let regrowConfigReserveBytes: UInt64 = 4 << 30
private let gib = 1 << 30

/// A real ordinary engine whose floor is UNKNOWN (Int.max): it has fixed
/// request workspace but no admission watermark to prove a floor with.
private func makeUnknownFloorBridge(modelId: String, grant: Int) -> EngineV2Bridge {
    let fixture = DeadlineAdmissionFixtureModel()
    let admission = AdmissionV2.Config(elementBytes: 4, fixedBytesPerRequest: 64 << 20)
    let engine = EngineV2(model: fixture, layerKinds: fixture.kinds,
        backend: CBv2ContiguousKVBackend(config: .init(bytesCapacity: grant)),
        cacheProvider: CBv2LayerCacheBank(layerKinds: fixture.kinds),
        schedulerConfig: .init(maxConcurrentRequests: 4, enablePrefixCache: false),
        loopConfig: CBv2EngineLoopConfig(idleRecheckInterval: 3_600),
        admissionConfig: admission)
    return EngineV2Bridge(engine: engine, modelId: modelId,
        tokenizer: TokenizerHandle(StubBridgeTokenizer()), eosTokenIds: [],
        kvBytesPerToken: 0, fixedRequestBytes: engine.resolvedFixedBytesPerRequest,
        admissionWatermarkFraction: nil, kvBackendKind: .contiguous)
}

private func sizing(weights: Int, rate: Int) -> SlotSizingSnapshot {
    .init(weightsBytes: weights, fp16KVBytesPerToken: rate, maxContextLength: 131_072, defaultMaxTokens: 8192)
}

/// Every event of `stream`, or nil if it hasn't finished within `limit`.
private func drain(_ stream: AsyncStream<GenerationEvent>, within limit: Duration) async -> [GenerationEvent]? {
    await withTaskGroup(of: [GenerationEvent]?.self) { group in
        group.addTask {
            var events: [GenerationEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        group.addTask {
            try? await Task.sleep(for: limit)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// A token reached the client: a text chunk, or completion tokens in the final usage.
private func isToken(_ event: GenerationEvent) -> Bool {
    switch event {
    case .chunk: return true
    case .info(_, let completionTokens, _, _): return completionTokens > 0
    default: return false
    }
}

/// A real zero-overhead engine on the default loop, so a submitted request
/// runs (the scenario bridges idle-recheck hourly and only report floors).
/// Its floor is the constant 1 GiB, so the idle republish doesn't affect it.
private func makeServingBridge(modelId: String, grant: Int) -> EngineV2Bridge {
    let fixture = DeadlineAdmissionFixtureModel()
    let admission = AdmissionV2.Config(elementBytes: 4, fixedBytesPerRequest: 0)
    let engine = EngineV2(model: fixture, layerKinds: fixture.kinds,
        backend: CBv2ContiguousKVBackend(config: .init(bytesCapacity: grant)),
        cacheProvider: CBv2LayerCacheBank(layerKinds: fixture.kinds),
        schedulerConfig: .init(maxConcurrentRequests: 4, enablePrefixCache: false),
        admissionConfig: admission)
    return EngineV2Bridge(engine: engine, modelId: modelId,
        tokenizer: TokenizerHandle(StubBridgeTokenizer()), eosTokenIds: [],
        kvBytesPerToken: 0, fixedRequestBytes: engine.resolvedFixedBytesPerRequest,
        admissionWatermarkFraction: admission.watermarkFraction, kvBackendKind: .contiguous)
}

/// The two regrow hosts behind one surface.
protocol RegrowHost {
    func setPhysical(_ bytes: UInt64) async
    func budget() async -> UInt64
    func install(_ id: String, _ bridge: EngineV2Bridge, weights: Int, rate: Int) async
    func setLastUsed(_ id: String, _ instant: ContinuousClock.Instant) async
    func regrow() async
    func awaitUnloads() async
    func hasSlot(_ id: String) async -> Bool
    func idleUnload() async -> Bool
    func setIdleUnload(_ enabled: Bool) async
    func markBusy(_ id: String) async
    func holdUnloads(_ hold: Bool) async
    func shortfall() async -> Int?
    func retainStaging(bytes: UInt64) async -> UUID
    func releaseStaging(_ id: UUID) async
}

private struct LoopHost: RegrowHost {
    let loop: ProviderLoop

    static func make() throws -> LoopHost {
        let config = ProviderLoopConfig(
            coordinatorURL: "ws://127.0.0.1:0/ignored",
            hardware: HardwareInfo(
                machineModel: "Mac14,14", chipName: "Apple M2 Ultra", chipFamily: .m2, chipTier: .ultra,
                memoryGb: 64, memoryAvailableGb: 56,
                cpuCores: CpuCores(total: 24, performance: 16, efficiency: 8),
                gpuCores: 76, memoryBandwidthGbs: 800),
            models: [],
            config: ProviderConfig(
                provider: ProviderSettings(name: "regrow-floor-test", memoryReserveGB: 4),
                backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 8),
                coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)))
        return LoopHost(loop: try ProviderLoop(config: config, attestationSigner: nil,
            kvBudgetForTesting: ScriptedProviderMemory.budget(
                physicalBytes: 64 << 30, configReserveBytes: regrowConfigReserveBytes)))
    }

    func setPhysical(_ bytes: UInt64) async {
        await loop.setEngineV2SlotHooksForTesting(.init(physicalMemoryBytes: bytes, retainedResidentBytes: 0,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
    }
    func budget() async -> UInt64 { await loop.fleetKVBudgetBytes(extraWeightBytes: 0) }
    func install(_ id: String, _ bridge: EngineV2Bridge, weights: Int, rate: Int) async {
        await loop.installModelSlotForTesting(modelId: id, container: makeRegrowContainer(),
            tokenizer: TokenizerHandle(StubBridgeTokenizer()), engineV2: bridge,
            sizing: sizing(weights: weights, rate: rate), modelType: "gemma4")
    }
    func setLastUsed(_ id: String, _ instant: ContinuousClock.Instant) async {
        await loop.setLastInferenceAtForTesting(modelId: id, instant)
    }
    func regrow() async { await loop.resliceGrowSurvivorsForTesting() }
    func awaitUnloads() async { await loop.awaitRegrowUnloadsForTesting() }
    func hasSlot(_ id: String) async -> Bool { await loop.hasModelSlotForTesting(id) }
    func idleUnload() async -> Bool { await loop.regrowIdleUnloadForTesting() }
    func setIdleUnload(_ enabled: Bool) async { await loop.setRegrowIdleUnloadForTesting(enabled) }
    func markBusy(_ id: String) async { await loop.markInFlightForTesting(modelId: id, requestId: "busy-\(id)") }
    func holdUnloads(_ hold: Bool) async { await loop.holdRegrowUnloadsForTesting(hold) }
    func shortfall() async -> Int? { await loop.lastRegrowShortfallForTesting() }
    func retainStaging(bytes: UInt64) async -> UUID { await loop.retainMTPStagingForTesting(bytes: bytes) }
    func releaseStaging(_ id: UUID) async { await loop.releaseMTPStagingForTesting(id) }
}

private struct ServerHost: RegrowHost {
    let server: StandaloneServer

    static func make() -> ServerHost { ServerHost(server: StandaloneServer(models: [])) }

    func setPhysical(_ bytes: UInt64) async {
        await server.setV2TestHooksForTesting(.init(physicalMemoryBytes: bytes, retainedResidentBytes: 0,
            makeEngine: { _, grant in InertStubEngine(kvBytesCapacity: grant) }))
    }
    func budget() async -> UInt64 { await server.fleetKVBudgetBytes(extraWeightBytes: 0) }
    func install(_ id: String, _ bridge: EngineV2Bridge, weights: Int, rate: Int) async {
        await server.installSlotForTesting(modelId: id, bridge: bridge,
            container: makeRegrowContainer(), tokenizer: TokenizerHandle(StubBridgeTokenizer()),
            sizing: sizing(weights: weights, rate: rate), modelType: "gemma4")
    }
    func setLastUsed(_ id: String, _ instant: ContinuousClock.Instant) async {
        await server.setLastUsedAtForTesting(modelId: id, instant)
    }
    func regrow() async { await server.resliceGrowSurvivors() }
    func awaitUnloads() async { await server.awaitRegrowUnloadsForTesting() }
    func hasSlot(_ id: String) async -> Bool { await server.hasSlotForTesting(id) }
    func idleUnload() async -> Bool { await server.regrowIdleUnloadForTesting() }
    func setIdleUnload(_ enabled: Bool) async { await server.setRegrowIdleUnloadForTesting(enabled) }
    func markBusy(_ id: String) async { await server.reserveSlotForTesting(modelId: id) }
    func holdUnloads(_ hold: Bool) async { await server.holdRegrowUnloadsForTesting(hold) }
    func shortfall() async -> Int? { await server.lastRegrowShortfallForTesting() }
    func retainStaging(bytes: UInt64) async -> UUID { await server.retainMTPStagingForTesting(bytes: bytes) }
    func releaseStaging(_ id: UUID) async { await server.releaseMTPStagingForTesting(id) }
}

enum HostKind: String, CaseIterable, Sendable {
    case providerLoop, standaloneServer

    func make() throws -> any RegrowHost {
        switch self {
        case .providerLoop: try LoopHost.make()
        case .standaloneServer: ServerHost.make()
        }
    }
}

/// Two zero-overhead survivors at half the budget each: 'stale' (last used an
/// hour ago) and 'fresh'. With `contract`, the budget is then contracted
/// DURABLY by re-installing 'fresh' with bigger weights, leaving 1.5 GiB:
/// below both minima (each min(1 GiB floor, share) = 1 GiB).
private func installStaleAndFresh(
    _ host: any RegrowHost, contract: Bool, servingStale: Bool = false
) async throws -> (stale: EngineV2Bridge, fresh: EngineV2Bridge, budget: Int) {
    await host.setPhysical(64 << 30)
    let budget = Int(await host.budget()) - 2 * gib
    let share = budget / 2
    let stale = servingStale
        ? makeServingBridge(modelId: "stale", grant: share)
        : ResliceFloorScenario.makeBridge(modelId: "stale", fixedRequestBytes: 0, grant: share)
    let fresh = ResliceFloorScenario.makeBridge(modelId: "fresh", fixedRequestBytes: 0, grant: share)
    await host.install("stale", stale, weights: gib, rate: 20_480)
    await host.install("fresh", fresh, weights: gib, rate: 20_480)
    await host.setLastUsed("stale", .now.advanced(by: .seconds(-3_600)))
    guard contract else { return (stale, fresh, Int(await host.budget())) }
    await host.install("fresh", fresh, weights: gib + budget - (3 << 29), rate: 20_480)
    let contracted = Int(await host.budget())
    try #require(contracted < 2 * gib, "the contracted budget holds fewer than both minima")
    return (stale, fresh, contracted)
}

@Suite("KV regrow keeps every survivor's floor (orchestration)", .serialized)
struct EngineV2RegrowFloorWiringTests {
    private static let physical: UInt64 = 64 << 30

    init() {
        // r10 runs a real request through a real EngineV2 (MLX ops).
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    // MARK: - Switch-independent

    @Test("r1: an unknown floor keeps its slot; the other survivor keeps min(floor, previous)",
          arguments: HostKind.allCases)
    func r1UnknownFloor(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setPhysical(Self.physical)
        let budget = Int(await host.budget()) - 2 * gib
        try #require(budget > 8 * gib, "the scenario budget is large enough")
        let unknown = makeUnknownFloorBridge(modelId: "unknown", grant: budget / 2)
        let known = ResliceFloorScenario.makeBridge(modelId: "known", fixedRequestBytes: 0, grant: 4 * gib)
        #expect(await unknown.minimumServiceableGrantBytes() == Int.max, "the fixture's floor is unknown")
        await host.install("unknown", unknown, weights: gib, rate: 65_536)
        await host.install("known", known, weights: gib, rate: 1_024)

        await host.regrow()

        #expect(await unknown.engineKVBytesCapacity() == budget / 2,
            "r1: an unknown floor keeps its previous grant")
        #expect(await known.engineKVBytesCapacity() >= gib,
            "r1: a known survivor keeps at least min(floor, previous)")
        await unknown.shutdown(); await known.shutdown()
    }

    @Test("r2: floors over budget, minima within it: nobody below min(floor, previous)",
          arguments: HostKind.allCases)
    func r2FloorsOverBudget(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setPhysical(Self.physical)
        // A slot a load funded at 2 GiB under a ~64 GiB floor, beside a 1 GiB-floor slot.
        let starved = ResliceFloorScenario.makeBridge(modelId: "starved",
            fixedRequestBytes: 60 << 30, grant: 2 * gib)
        let small = ResliceFloorScenario.makeBridge(modelId: "small", fixedRequestBytes: 0, grant: 5 * gib)
        #expect(await starved.minimumServiceableGrantBytes() > Int(await host.budget()),
            "the starved slot's floor alone exceeds the budget")
        await host.install("starved", starved, weights: gib, rate: 65_536)
        await host.install("small", small, weights: gib, rate: 1_024)

        await host.regrow()

        #expect(await starved.engineKVBytesCapacity() >= 2 * gib,
            "r2: a starved survivor keeps its previous grant")
        #expect(await small.engineKVBytesCapacity() >= gib,
            "r2: a small-weight survivor keeps its floor")
        let starvedKept = await host.hasSlot("starved")
        let smallKept = await host.hasSlot("small")
        #expect(starvedKept && smallKept, "r2: no unload while Σ min(floor, previous) fits")
        await starved.shutdown(); await small.shutdown()
    }

    @Test("r4: below 1 GiB the heartbeat advertises 0 / 0 and the allowance refuses; the internal width is unchanged")
    func r4AdvertisedZeroBelowMinimum() async {
        let bridge = ResliceFloorScenario.makeBridge(modelId: "r4", fixedRequestBytes: 0, grant: 2 * gib,
            kvBytesPerToken: 4_096)
        let configured = await bridge.backendSlotCapacity().maxConcurrency
        let internalWidth = await bridge.effectiveServingConcurrency(allowExpansion: true)
        await bridge.updateKVBytesCapacity(512 << 20)
        #expect(await bridge.lastRequestedKVBytesCapacity == 512 << 20, "r4: the grant is set by a real resize")
        let below = await bridge.backendSlotCapacity()
        #expect(below.maxConcurrency == 0, "r4: below 1 GiB the heartbeat advertises width 0")
        #expect(below.activeTokenBudgetMax == 0, "r4: below 1 GiB the heartbeat advertises a zero token budget")
        let granted = await bridge.acquireServiceAllowance(requestID: "r4-below")
        await bridge.releaseServiceAllowance(requestID: "r4-below")
        #expect(!granted, "r4: below 1 GiB the service allowance refuses")
        #expect(await bridge.effectiveServingConcurrency(allowExpansion: true) == internalWidth,
            "r4: the internal width is unchanged below 1 GiB")
        for grant in [gib, 2 * gib] {
            await bridge.updateKVBytesCapacity(grant)
            #expect(await bridge.backendSlotCapacity().maxConcurrency == configured,
                "r4 control: at or above 1 GiB the advertised width is unchanged")
            let allowed = await bridge.acquireServiceAllowance(requestID: "r4-control")
            await bridge.releaseServiceAllowance(requestID: "r4-control")
            #expect(allowed, "r4 control: at or above 1 GiB the allowance grants")
        }
        await bridge.shutdown()
    }

    @Test("r6 / r6b / r6c: a lone survivor shrinks to the budget, advertises width 0 below 1 GiB, and regains it",
          arguments: HostKind.allCases)
    func r6LoneSurvivor(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setPhysical(Self.physical)
        let lone = ResliceFloorScenario.makeBridge(modelId: "lone", fixedRequestBytes: 0, grant: 4 * gib)
        let configured = await lone.backendSlotCapacity().maxConcurrency
        let full = Int(await host.budget())
        // Weights that leave ~512 MiB of fleet budget for the one survivor.
        await host.install("lone", lone, weights: full - (512 << 20), rate: 20_480)
        let tight = Int(await host.budget())
        try #require(tight > 0 && tight < gib, "the lone survivor's budget is below 1 GiB")

        await host.regrow()
        #expect(await host.hasSlot("lone"), "r6: the only survivor is never unloaded")
        #expect(await lone.engineKVBytesCapacity() == tight, "r6: the lone survivor shrinks to the budget")
        #expect(await lone.lastRequestedKVBytesCapacity == tight, "r6: the regrow's resize sets the grant")
        #expect(await lone.backendSlotCapacity().maxConcurrency == 0,
            "r6b: a lone survivor below 1 GiB advertises width 0")

        // Restore by weights: re-sizing the slot to 1 GiB of weights frees the budget.
        await host.install("lone", lone, weights: gib, rate: 20_480)
        await host.regrow()
        #expect(await lone.engineKVBytesCapacity() >= gib, "r6c: the restored budget restores its floor")
        #expect(await lone.backendSlotCapacity().maxConcurrency == configured,
            "r6c: the restored budget restores its advertised width")
        await lone.shutdown()
    }

    @Test("T2: every survivor busy: no unload, even switched on; the base split; the shortfall",
          arguments: HostKind.allCases)
    func t2AllBusyKeepsTheBaseSplit(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setIdleUnload(true)
        let (stale, fresh, contracted) = try await installStaleAndFresh(host, contract: true)
        await host.markBusy("stale")
        await host.markBusy("fresh")

        await host.regrow()
        await host.awaitUnloads()

        let staleKept = await host.hasSlot("stale")
        let freshKept = await host.hasSlot("fresh")
        #expect(staleKept && freshKept, "T2: no busy survivor is unloaded")
        #expect(await host.shortfall() == 2 * gib - contracted,
            "T2: the shortfall is Σ min(floor, previous) minus the budget")
        await stale.shutdown(); await fresh.shutdown()
    }

    @Test("K1: the idle-unload switch is off by default, in the config and in both hosts")
    func k1SwitchDefaultsOff() async throws {
        let decoded = try JSONDecoder().decode(BackendSettings.self, from: Data("{}".utf8))
        #expect(decoded.regrowIdleUnload == false, "K1: an absent regrow_idle_unload decodes as off")
        let set = try JSONDecoder().decode(BackendSettings.self, from: Data(#"{"regrow_idle_unload": true}"#.utf8))
        #expect(set.regrowIdleUnload == true, "K1: regrow_idle_unload = true decodes as on")
        #expect(BackendSettings().regrowIdleUnload == false, "K1: the memberwise default is off")
        for kind in HostKind.allCases {
            let host = try kind.make()
            #expect(await host.idleUnload() == false, "K1: \(kind.rawValue) starts with the switch off")
        }
    }

    @Test("r8 pin: unknown-floor survivors over a contracted budget take the base split, no unload",
          arguments: HostKind.allCases)
    func r8UnknownOnlyTakesTheBase(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setIdleUnload(true)
        await host.setPhysical(Self.physical)
        let budget = Int(await host.budget()) - 2 * gib
        let first = makeUnknownFloorBridge(modelId: "unknown-old", grant: budget / 2)
        let second = makeUnknownFloorBridge(modelId: "unknown-new", grant: budget / 2)
        await host.install("unknown-old", first, weights: gib, rate: 20_480)
        await host.install("unknown-new", second, weights: gib, rate: 20_480)
        await host.setLastUsed("unknown-old", .now.advanced(by: .seconds(-3_600)))
        // Contract by weights: re-sizing 'unknown-new' leaves half the budget, under Σ previous grants.
        await host.install("unknown-new", second, weights: gib + budget / 2, rate: 20_480)
        let contracted = Int(await host.budget())
        try #require(contracted < budget, "the contracted budget can't hold both previous grants")

        await host.regrow()
        await host.awaitUnloads()

        let oldKept = await host.hasSlot("unknown-old")
        let newKept = await host.hasSlot("unknown-new")
        #expect(oldKept && newKept, "r8: no unload when no known slot breaks its bound")
        let total = await first.engineKVBytesCapacity() + second.engineKVBytesCapacity()
        #expect(total <= contracted, "r8: the base split fits the budget")
        await first.shutdown(); await second.shutdown()
    }

    // MARK: - Tier a: the idle-victim unload (switch ON), with OFF controls

    @Test("r3 / r9 / K5: switched on, a durable contraction unloads the LRU idle survivor; off, it unloads nobody",
          arguments: HostKind.allCases)
    func r3ContractionUnloadsLRU(kind: HostKind) async throws {
        let on = try kind.make()
        await on.setIdleUnload(true)
        let (stale, fresh, _) = try await installStaleAndFresh(on, contract: true)
        await on.regrow()
        await on.awaitUnloads()
        #expect(!(await on.hasSlot("stale")), "r3: the least recently used survivor is unloaded")
        #expect(await on.hasSlot("fresh"), "r9: the just-used survivor is kept")
        await stale.shutdown(); await fresh.shutdown()

        let off = try kind.make()
        let (offStale, offFresh, offBudget) = try await installStaleAndFresh(off, contract: true)
        await off.regrow()
        await off.awaitUnloads()
        let staleKept = await off.hasSlot("stale")
        let freshKept = await off.hasSlot("fresh")
        #expect(staleKept && freshKept, "K5: switched off, the same contraction unloads nobody")
        let total = await offStale.engineKVBytesCapacity() + offFresh.engineKVBytesCapacity()
        #expect(total <= offBudget, "K5: switched off, the base split fits the budget")
        await offStale.shutdown(); await offFresh.shutdown()
    }

    @Test("r5: switched on, a busy survivor is never the victim, even as the least recently used",
          arguments: HostKind.allCases)
    func r5BusyIsNeverTheVictim(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setIdleUnload(true)
        let (stale, fresh, _) = try await installStaleAndFresh(host, contract: true)
        await host.markBusy("stale")
        await host.regrow()
        await host.awaitUnloads()
        #expect(!(await host.hasSlot("fresh")), "r5: the idle survivor is the victim")
        #expect(await host.hasSlot("stale"), "r5: the busy survivor is kept")
        await stale.shutdown(); await fresh.shutdown()
    }

    @Test("r7: switched on, a pending idle victim stays at ceiling 0 through a second regrow",
          arguments: HostKind.allCases)
    func r7PendingVictimStaysAtZero(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setIdleUnload(true)
        let (stale, fresh, contracted) = try await installStaleAndFresh(host, contract: true)
        await host.holdUnloads(true)
        await host.regrow()
        await host.regrow()
        #expect(await stale.engineKVBytesCapacity() == 0, "r7: the pending victim stays at ceiling 0")
        #expect(await fresh.engineKVBytesCapacity() <= contracted, "r7: the kept survivor fits the budget")
        await host.holdUnloads(false)
        await host.awaitUnloads()
        await stale.shutdown(); await fresh.shutdown()
    }

    @Test("r10: switched on, a submit to a pending idle victim gets the retryable marker with no token",
          arguments: HostKind.allCases)
    func r10SubmitToPendingVictim(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setIdleUnload(true)
        let (stale, fresh, _) = try await installStaleAndFresh(host, contract: true, servingStale: true)
        await host.holdUnloads(true)
        await host.regrow()
        let request = ChatCompletionRequest(model: "stale", messages: [], max_tokens: 1)
        let stream = await stale.submitTokenized(promptTokens: [1, 1], request: request,
            requestId: "r10-pending", cacheEnabled: false)
        let events = try #require(await drain(stream, within: .seconds(10)), "r10: the request ends within 10 s")
        let errors = events.compactMap { event -> String? in
            if case .error(let message) = event { return message } else { return nil }
        }
        #expect(!events.contains(where: isToken) && errors.count == 1
            && errors[0].hasPrefix("token_budget_exhausted:"),
            "r10: the pending victim refuses with the retryable marker before any token")
        await host.holdUnloads(false)
        await host.awaitUnloads()
        await stale.shutdown(); await fresh.shutdown()
    }

    @Test("T1: switched on, the idle survivor goes and the busy ones take the base split; off, nobody goes",
          arguments: HostKind.allCases)
    func t1IdleFirstThenTheBaseSplit(kind: HostKind) async throws {
        for enabled in [true, false] {
            let host = try kind.make()
            await host.setIdleUnload(enabled)
            await host.setPhysical(Self.physical)
            let budget = Int(await host.budget()) - 3 * gib
            let share = budget / 3
            let idle = ResliceFloorScenario.makeBridge(modelId: "idle", fixedRequestBytes: 0, grant: share)
            let busyA = ResliceFloorScenario.makeBridge(modelId: "busy-a", fixedRequestBytes: 0, grant: share)
            let busyB = ResliceFloorScenario.makeBridge(modelId: "busy-b", fixedRequestBytes: 0, grant: share)
            await host.install("idle", idle, weights: gib, rate: 20_480)
            await host.install("busy-a", busyA, weights: gib, rate: 20_480)
            await host.install("busy-b", busyB, weights: gib, rate: 20_480)
            await host.markBusy("busy-a")
            await host.markBusy("busy-b")
            // What the busy pair holds before the contraction.
            let uncontracted = await busyA.engineKVBytesCapacity() + busyB.engineKVBytesCapacity()
            // Contract durably to 1.5 GiB: below the two busy minima (each min(1 GiB floor, share) = 1 GiB)
            // while the idle one is resident. Its unload frees its 1 GiB of weights, so the budget after it
            // goes is 2.5 GiB: at or above those minima, and still below the pair's uncontracted total.
            await host.install("busy-b", busyB, weights: gib + budget - (3 << 29), rate: 20_480)
            let contracted = Int(await host.budget())
            try #require(contracted < 2 * gib, "the contracted budget holds fewer than the two busy minima")
            try #require(contracted + gib < uncontracted,
                "the budget after the idle one goes still binds the busy pair")

            await host.regrow()
            await host.awaitUnloads()
            // The budget once the unloads are done: an unload's own regrow grows the survivors into the
            // weights it frees (ProviderLoop+ModelLoading.swift, unloadModel).
            let after = Int(await host.budget())

            let busyAKept = await host.hasSlot("busy-a")
            let busyBKept = await host.hasSlot("busy-b")
            let idleKept = await host.hasSlot("idle")
            let busyKept = busyAKept && busyBKept
            let total = await busyA.engineKVBytesCapacity() + busyB.engineKVBytesCapacity()
            if enabled {
                #expect(!idleKept, "T1: switched on, the idle survivor is unloaded")
                #expect(busyKept, "T1: the busy survivors are kept")
                #expect(total <= after, "T1: the busy survivors fit the budget left after the unload")
                #expect(total < uncontracted, "T1: the busy survivors still contract")
                let minimum = min(gib, share)
                let busyACapacity = await busyA.engineKVBytesCapacity()
                let busyBCapacity = await busyB.engineKVBytesCapacity()
                #expect(busyACapacity >= minimum && busyBCapacity >= minimum,
                    "T1: each busy survivor keeps min(floor, previous)")
            } else {
                #expect(idleKept && busyKept, "T1 off: nobody is unloaded")
                let all = await total + idle.engineKVBytesCapacity()
                #expect(all <= contracted, "T1 off: the base split fits the budget")
            }
            await idle.shutdown(); await busyA.shutdown(); await busyB.shutdown()
        }
    }

    @Test("A: switched on, a transient (MTP staging) contraction whose durable budget fits unloads nobody",
          arguments: HostKind.allCases)
    func aTransientContractionKeepsTheIdle(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setIdleUnload(true)
        let (stale, fresh, budget) = try await installStaleAndFresh(host, contract: false)
        let staging = await host.retainStaging(bytes: UInt64(budget - (3 << 29)))
        let contracted = Int(await host.budget())
        try #require(contracted < 2 * gib, "staging leaves fewer than both minima")

        await host.regrow()
        await host.awaitUnloads()

        let staleKept = await host.hasSlot("stale")
        let freshKept = await host.hasSlot("fresh")
        #expect(staleKept && freshKept, "A: a transient contraction unloads nobody")
        #expect(await host.shortfall() == 2 * gib - contracted, "A: the shortfall against the real budget")
        await host.releaseStaging(staging)
        await stale.shutdown(); await fresh.shutdown()
    }

    @Test("A-control: switched on, the same survivors under a DURABLE contraction lose the LRU idle one",
          arguments: HostKind.allCases)
    func aControlDurableContractionUnloads(kind: HostKind) async throws {
        let host = try kind.make()
        await host.setIdleUnload(true)
        let (stale, fresh, _) = try await installStaleAndFresh(host, contract: true)
        await host.regrow()
        await host.awaitUnloads()
        #expect(!(await host.hasSlot("stale")), "A-control: a durable contraction unloads the LRU idle survivor")
        await stale.shutdown(); await fresh.shutdown()
    }
}

// MARK: - Admission against a pending victim (switch ON)
//
// Appended so every line above keeps its number. The regrow's test holds are
// DEBUG-only.

#if DEBUG
/// Every point a regrow's test hold fired at, in order.
private final class RegrowHoldLog: @unchecked Sendable {
    private let lock = NSLock()
    private var points: [RegrowHoldPoint] = []
    func record(_ point: RegrowHoldPoint) { lock.withLock { points.append(point) } }
    var snapshot: [RegrowHoldPoint] { lock.withLock { points } }
}

/// The messages a coordinator request sent back.
private final class RegrowMessageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [OutboundMessage] = []
    func record(_ message: OutboundMessage) { lock.withLock { messages.append(message) } }
    var accepted: Int {
        lock.withLock { messages.filter { if case .inferenceAccepted = $0 { true } else { false } }.count }
    }
    var capacityRefusals: Int {
        lock.withLock {
            messages.filter {
                if case .inferenceError(_, let failure, _) = $0 { failure.code == .capacity && failure.statusCode == 503 }
                else { false }
            }.count
        }
    }
}

/// A regrow host whose regrow a test can hold, with its own local admission.
protocol RegrowHoldHost: RegrowHost, Sendable {
    func setHold(_ hold: (@Sendable (RegrowHoldPoint) async -> Void)?) async
    /// The host's own local admission for `id`: nil when it admits (the lease
    /// is released at once), else what it refused with.
    func localAdmission(_ id: String) async -> String?
}

/// What an admission refused with: a rejection's message, else the error.
private func refusal(_ error: any Error) -> String {
    if case MultiModelBatchSchedulerEngineError.requestRejected(let message) = error { return message }
    return String(describing: error)
}

extension LoopHost: RegrowHoldHost {
    func setHold(_ hold: (@Sendable (RegrowHoldPoint) async -> Void)?) async {
        await loop.setRegrowHoldForTesting(hold)
    }
    func localAdmission(_ id: String) async -> String? {
        do {
            let acquired = try await loop.acquireModelForLocal(id)
            await acquired.releaseToken.fire()
            return nil
        } catch {
            return refusal(error)
        }
    }
}

extension ServerHost: RegrowHoldHost {
    func setHold(_ hold: (@Sendable (RegrowHoldPoint) async -> Void)?) async {
        await server.setRegrowHoldForTesting(hold)
    }
    func localAdmission(_ id: String) async -> String? {
        do {
            let acquired = try await server.acquireModel(id)
            await acquired.releaseToken.fire()
            return nil
        } catch {
            return refusal(error)
        }
    }
}

extension HostKind {
    func makeHoldHost() throws -> any RegrowHoldHost {
        switch self {
        case .providerLoop: try LoopHost.make()
        case .standaloneServer: ServerHost.make()
        }
    }
}

extension EngineV2RegrowFloorWiringTests {
    @Test("R-ii: switched on, a victim that turns busy before its turn keeps its ceiling; a pending victim refuses new work",
          arguments: HostKind.allCases)
    func rIIBusyBeforeItsTurnIsSkipped(kind: HostKind) async throws {
        let host = try kind.makeHoldHost()
        await host.setIdleUnload(true)
        await host.setPhysical(Self.physical)
        let share = (Int(await host.budget()) - 3 * gib) / 3
        let old = makeServingBridge(modelId: "old", grant: share)
        let mid = ResliceFloorScenario.makeBridge(modelId: "mid", fixedRequestBytes: 0, grant: share)
        let small = ResliceFloorScenario.makeBridge(modelId: "small", fixedRequestBytes: 0, grant: 256 << 20)
        // old holds only 64 MiB of weights: each victim is judged against the
        // durable budget the ones before it free, and old's unload alone frees
        // too little for mid's and small's minima.
        await host.install("old", old, weights: 64 << 20, rate: 20_480)
        await host.install("mid", mid, weights: gib, rate: 20_480)
        await host.install("small", small, weights: gib, rate: 20_480)
        await host.setLastUsed("old", .now.advanced(by: .seconds(-3_600)))
        await host.setLastUsed("mid", .now.advanced(by: .seconds(-1_800)))
        await host.markBusy("small")
        // Contract durably to 1.125 GiB: small's floor fits, but not mid's and
        // small's minima (1 GiB + 256 MiB), even with old's 64 MiB freed, so
        // the plan unloads old, then mid, and grows small to the whole budget.
        let installed = Int(await host.budget())
        await host.install("small", small, weights: gib + installed - (9 << 27), rate: 20_480)
        let contracted = Int(await host.budget())
        try #require(contracted >= gib && contracted < gib + (256 << 20),
            "the contracted budget holds one floor but not mid's and small's minima")
        let bridges = ["old": old, "mid": mid, "small": small]
        var before: [String: Int] = [:]
        for (id, bridge) in bridges { before[id] = await bridge.engineKVBytesCapacity() }
        let frozen = before
        let log = RegrowHoldLog()
        await host.holdUnloads(true)
        await host.setHold { point in
            log.record(point)
            var live: [String: Int] = [:]
            for (id, bridge) in bridges { live[id] = await bridge.engineKVBytesCapacity() }
            #expect(live.allSatisfy { $0.value <= frozen[$0.key] ?? 0 },
                "R-ii: no ceiling is above its pre-regrow value in a hold")
            switch point {
            case .victimAtZero("old"):
                #expect(live["old"] == 0, "R-ii: the first victim is at ceiling 0 in its hold")
                #expect(live.values.reduce(0, +) <= frozen.values.reduce(0, +) - (frozen["old"] ?? 0),
                    "R-ii: in the hold the live sum has fallen by the first victim's grant")
                #expect(await host.localAdmission("old") == EngineV2KVSizing.regrowUnloadingRefusal,
                    "R-ii: the host's local admission refuses a pending victim")
                let request = ChatCompletionRequest(model: "old", messages: [], max_tokens: 1)
                let stream = await old.submitTokenized(promptTokens: [1, 1], request: request,
                    requestId: "rii-pending", cacheEnabled: false)
                let events = await drain(stream, within: .seconds(10)) ?? []
                let errors = events.compactMap { event -> String? in
                    if case .error(let message) = event { return message } else { return nil }
                }
                #expect(!events.contains(where: isToken) && errors.count == 1
                    && errors[0].hasPrefix("token_budget_exhausted:"),
                    "R-ii: a submit to the pending victim gets the retryable marker before any token")
                // mid turns busy before its turn comes.
                await host.markBusy("mid")
            case .replan:
                #expect(live["mid"] == frozen["mid"], "R-ii: the skipped victim kept its ceiling")
                #expect(live["small"] == frozen["small"], "R-ii: the pass that missed a victim grew nobody")
            default:
                break
            }
        }

        await host.regrow()
        await host.setHold(nil)

        #expect(log.snapshot == [.victimAtZero("old"), .replan],
            "R-ii: the hold fired once for the first victim, then once before the one re-plan")
        var after = 0
        for bridge in bridges.values { after += await bridge.engineKVBytesCapacity() }
        #expect(after <= contracted, "R-ii: after the re-plan the live ceilings fit the budget")
        #expect(await mid.engineKVBytesCapacity() > 0, "R-ii: the victim that turned busy keeps a ceiling")
        await host.holdUnloads(false)
        await host.awaitUnloads()
        #expect(!(await host.hasSlot("old")), "R-ii: the first victim is unloaded")
        #expect(await host.hasSlot("mid"), "R-ii: the victim that turned busy keeps its slot")
        await old.shutdown(); await mid.shutdown(); await small.shutdown()
    }

    @Test("R-iv: switched on, a victim with work at ceiling 0 gets its exact grant back and stays",
          arguments: HostKind.allCases)
    func rIVWorkAtZeroRestoresTheGrant(kind: HostKind) async throws {
        let host = try kind.makeHoldHost()
        await host.setIdleUnload(true)
        await host.setPhysical(Self.physical)
        let half = (Int(await host.budget()) - 2 * gib) / 2
        let stale = ResliceFloorScenario.makeBridge(modelId: "stale", fixedRequestBytes: 0, grant: half)
        let fresh = ResliceFloorScenario.makeBridge(modelId: "fresh", fixedRequestBytes: 0, grant: 256 << 20)
        await host.install("stale", stale, weights: gib, rate: 20_480)
        await host.install("fresh", fresh, weights: gib, rate: 20_480)
        await host.setLastUsed("stale", .now.advanced(by: .seconds(-3_600)))
        await host.markBusy("fresh")
        // Contract durably to 1.125 GiB: stale's and fresh's minima (1 GiB +
        // 256 MiB) don't fit, so the plan unloads stale and grows fresh.
        let installed = Int(await host.budget())
        await host.install("fresh", fresh, weights: gib + installed - (9 << 27), rate: 20_480)
        let contracted = Int(await host.budget())
        try #require(contracted >= gib && contracted < gib + (256 << 20),
            "the contracted budget holds one floor but not both minima")
        let staleBefore = await stale.engineKVBytesCapacity()
        let freshBefore = await fresh.engineKVBytesCapacity()
        let log = RegrowHoldLog()
        await host.holdUnloads(true)
        await host.setHold { point in
            log.record(point)
            switch point {
            case .victimAtZero("stale"):
                #expect(await stale.engineKVBytesCapacity() == 0, "R-iv: the victim is at ceiling 0 in its hold")
                #expect(await fresh.engineKVBytesCapacity() == freshBefore, "R-iv: nobody grew before the hold")
                // Work no admission path saw lands on the victim at ceiling 0.
                await host.markBusy("stale")
            case .replan:
                #expect(await stale.engineKVBytesCapacity() == staleBefore,
                    "R-iv: the rolled-back victim has exactly its previous grant")
                #expect(await fresh.engineKVBytesCapacity() == freshBefore,
                    "R-iv: the rolled-back pass grew nobody")
            default:
                break
            }
        }

        await host.regrow()
        await host.setHold(nil)

        #expect(log.snapshot == [.victimAtZero("stale"), .replan],
            "R-iv: the hold fired once for the victim, then once before the one re-plan")
        let after = await stale.engineKVBytesCapacity() + fresh.engineKVBytesCapacity()
        #expect(after <= contracted, "R-iv: after the re-plan the live ceilings fit the budget")
        #expect(await stale.engineKVBytesCapacity() > 0, "R-iv: the victim with work is back above ceiling 0")
        await host.holdUnloads(false)
        await host.awaitUnloads()
        #expect(await host.hasSlot("stale"), "R-iv: the victim with work keeps its slot")
        await stale.shutdown(); await fresh.shutdown()
    }

    @Test("T1 strict: switched on, every ceiling fits the contracted budget at the victim's ceiling 0 and right after the regrow, while its weights are resident",
          arguments: HostKind.allCases)
    func t1StrictWhileTheVictimIsResident(kind: HostKind) async throws {
        let host = try kind.makeHoldHost()
        await host.setIdleUnload(true)
        await host.setPhysical(Self.physical)
        let budget = Int(await host.budget()) - 3 * gib
        let share = budget / 3
        let idle = ResliceFloorScenario.makeBridge(modelId: "idle", fixedRequestBytes: 0, grant: share)
        let busyA = ResliceFloorScenario.makeBridge(modelId: "busy-a", fixedRequestBytes: 0, grant: share)
        let busyB = ResliceFloorScenario.makeBridge(modelId: "busy-b", fixedRequestBytes: 0, grant: share)
        await host.install("idle", idle, weights: gib, rate: 20_480)
        await host.install("busy-a", busyA, weights: gib, rate: 20_480)
        await host.install("busy-b", busyB, weights: gib, rate: 20_480)
        await host.markBusy("busy-a")
        await host.markBusy("busy-b")
        // T1's contraction: 1.5 GiB, below the two busy minima while the idle one is resident.
        await host.install("busy-b", busyB, weights: gib + budget - (3 << 29), rate: 20_480)
        let contracted = Int(await host.budget())
        try #require(contracted < 2 * gib, "the contracted budget holds fewer than the two busy minima")
        let bridges = [idle, busyA, busyB]
        let log = RegrowHoldLog()
        await host.holdUnloads(true)
        await host.setHold { point in
            log.record(point)
            guard case .victimAtZero = point else { return }
            var total = 0
            for bridge in bridges { total += await bridge.engineKVBytesCapacity() }
            #expect(total <= contracted,
                "T1 strict: at the victim's ceiling 0, the ceilings fit the budget that still counts its weights")
        }

        await host.regrow()
        await host.setHold(nil)

        #expect(log.snapshot == [.victimAtZero("idle")], "T1 strict: the hold fired once, for the idle survivor")
        var total = 0
        for bridge in bridges { total += await bridge.engineKVBytesCapacity() }
        #expect(await host.hasSlot("idle"), "T1 strict: the victim is still resident while its unload is held")
        #expect(total <= contracted,
            "T1 strict: right after the regrow, the ceilings fit the budget that still counts the victim's weights")

        await host.holdUnloads(false)
        await host.awaitUnloads()
        #expect(!(await host.hasSlot("idle")), "T1 strict: then the idle survivor is unloaded")
        let after = Int(await host.budget())
        let busyACapacity = await busyA.engineKVBytesCapacity()
        let busyBCapacity = await busyB.engineKVBytesCapacity()
        #expect(busyACapacity + busyBCapacity <= after, "T1 strict: the unload's regrow grows them within what it frees")
        let minimum = min(gib, share)
        #expect(busyACapacity >= minimum && busyBCapacity >= minimum,
            "T1 strict: each busy survivor then keeps min(floor, previous)")
        await idle.shutdown(); await busyA.shutdown(); await busyB.shutdown()
    }

    @Test("R-i coordinator: a request for a model a regrow is unloading is refused before acceptance")
    func rICoordinatorRefusesAPendingModel() async throws {
        let budget = GlobalKVCacheBudget(capFraction: 0.9, activationReserveBytes: 0) {
            .init(total: 64 << 30, active: 0, cache: 0, systemAvailable: 64 << 30)
        }
        let hardware = HardwareInfo(machineModel: "Mac16,5", chipName: "Apple M4 Max",
            chipFamily: .m4, chipTier: .max, memoryGb: 64, memoryAvailableGb: 64,
            cpuCores: .init(total: 16, performance: 12, efficiency: 4),
            gpuCores: 40, memoryBandwidthGbs: 546)
        let loop = try ProviderLoop(config: .init(coordinatorURL: "ws://127.0.0.1:0/unused",
            hardware: hardware, models: [], config: .init(provider: .init(name: "regrow-admission"),
                backend: .init(), coordinator: .init(heartbeatIntervalSecs: 60))),
            attestationSigner: nil, kvBudgetForTesting: budget)
        let engine = PrefillScriptEngine()
        let tokenizer = CancelledPrefixTokenizer(prompt: [1, 2, 3])
        let bridge = EngineV2Bridge(engine: engine, modelId: "fixture-model",
            tokenizer: TokenizerHandle(tokenizer), eosTokenIds: [],
            kvBytesPerToken: 4_000, kvBudget: budget)
        let runtime = EngineV2Runtime()
        await runtime.register(modelId: "fixture-model", bridge: bridge)
        await loop.setEngineV2RuntimeForTesting(runtime)
        await loop.installModelSlotForTesting(modelId: "fixture-model",
            container: cancelledPrefixContainer(tokenizer: tokenizer),
            tokenizer: TokenizerHandle(tokenizer), engineV2: bridge,
            sizing: .init(weightsBytes: 0, fp16KVBytesPerToken: 4_000,
                maxContextLength: 8192, defaultMaxTokens: 4096))
        let sender = NodeKeyPair.generate()
        let payload = try JSONSerialization.data(withJSONObject: [
            "model": "fixture-model", "messages": [["role": "user", "content": "fixture"]],
            "max_tokens": 1, "stream": true, "reasoning_parser": "none",
        ])
        let recipient = await loop.keyPair.publicKeyBytes

        await loop.markRegrowPendingForTesting("fixture-model")
        let pending = RegrowMessageRecorder()
        await loop.handleInferenceRequest(requestId: "regrow-pending",
            ciphertext: try sender.encrypt(recipientPublicKey: recipient, plaintext: payload),
            senderPublicKey: sender.publicKeyBytes, cacheReceiptNonce: nil,
            authenticatedCacheScope: "test-tenant", send: SendHandle(pending.record))
        #expect(pending.accepted == 0, "R-i: a request for a pending victim is never accepted")
        #expect(pending.capacityRefusals == 1, "R-i: it gets one retryable capacity refusal (503)")

        // Control: the same request once the mark clears is accepted.
        await loop.clearRegrowPendingForTesting("fixture-model")
        let control = RegrowMessageRecorder()
        await loop.handleInferenceRequest(requestId: "regrow-control",
            ciphertext: try sender.encrypt(recipientPublicKey: recipient, plaintext: payload),
            senderPublicKey: sender.publicKeyBytes, cacheReceiptNonce: nil,
            authenticatedCacheScope: "test-tenant", send: SendHandle(control.record))
        #expect(control.accepted == 1, "R-i control: with no regrow mark the same request is accepted")

        // Finish whatever reached the engine.
        let admitted = pending.accepted + control.accepted
        let until = ContinuousClock.now + .seconds(3)
        while engine.continuations.count < admitted, ContinuousClock.now < until {
            try await Task.sleep(for: .milliseconds(1))
        }
        for continuation in engine.continuations {
            continuation.yield(.finished(reason: .length, usage: .init(promptTokens: 3, completionTokens: 0)))
            continuation.finish()
        }
        await bridge.shutdown()
        _ = await runtime.unregister(modelId: "fixture-model")
    }
}
#endif
