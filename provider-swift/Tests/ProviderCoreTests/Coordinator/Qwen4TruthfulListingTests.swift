// Copyright © 2026 Eigen Labs.
import Foundation
import Testing
@testable import ProviderCore

/// OPEN #13b: a Mac advertises Qwen4-35B-A3B to the coordinator only when it
/// can load it now (`Qwen4TruthfulListing`). Every other model is advertised
/// as before; `DARKBLOOM_QWEN4_TRUTHFUL_LISTING=0` restores today's listing.
@Suite("Qwen4 truthful listing: advertised only where it can load")
struct Qwen4TruthfulListingTests {
    /// Memory residency: every weight × 1.2.
    static let qwen4 = ModelInfo(id: "test/qwen4-a3b", modelType: "qwen4_moe", sizeBytes: 1, estimatedMemoryGb: 39.36)
    static let qwen4Text = ModelInfo(id: "test/qwen4-a3b-text", modelType: "qwen4_moe_text", sizeBytes: 1,
                                     estimatedMemoryGb: 39.36)
    static let other = ModelInfo(id: "test/other", modelType: "gpt_oss", sizeBytes: 1, estimatedMemoryGb: 13.5)
    static let bigOther = ModelInfo(id: "test/big-other", modelType: "qwen3_5_moe", sizeBytes: 1, estimatedMemoryGb: 80)

    static func capacity(free: Double, headroom: Double = 6.5, loaded: [String] = []) -> BackendCapacity {
        BackendCapacity(
            slots: loaded.map {
                BackendSlotCapacity(model: $0, state: "idle", numRunning: 0, numWaiting: 0, activeTokens: 0,
                                    maxTokensPotential: 0)
            },
            gpuMemoryActiveGb: 0, gpuMemoryPeakGb: 0, gpuMemoryCacheGb: 0, totalMemoryGb: 64,
            freeForLoadGb: free, loadHeadroomGb: headroom)
    }

    @Test func aMacTooSmallDoesNotListQwen4AndTheSwitchRestoresIt() {
        let small = Self.capacity(free: 31.1)
        let models = [Self.qwen4, Self.qwen4Text, Self.other]
        let on = Qwen4TruthfulListing.filter(models, capacity: small, enabled: true)
        #expect(on.models.map(\.id) == [Self.other.id])
        #expect(on.decisions.map(\.modelID) == [Self.qwen4.id, Self.qwen4Text.id])
        #expect(on.decisions.allSatisfy { !$0.advertised })
        let line = on.decisions[0].line
        #expect(line.contains("NOT advertised") && line.contains("39.4 GB") && line.contains("31.1 GB")
                && line.contains("6.5 GB") && line.contains(Qwen4TruthfulListing.environmentKey))
        let off = Qwen4TruthfulListing.filter(models, capacity: small, enabled: false)
        #expect(off.models.map(\.id) == models.map(\.id) && off.decisions.isEmpty)
    }

    @Test func anotherModelOnTheSameMacIsUnaffected() {
        // Even one larger than this Mac can load: only Qwen4 is gated.
        let listing = Qwen4TruthfulListing.filter([Self.other, Self.bigOther], capacity: Self.capacity(free: 10),
                                                  enabled: true)
        #expect(listing.models.map(\.id) == [Self.other.id, Self.bigOther.id] && listing.decisions.isEmpty)
        // Flash-Next is not gated either.
        let flash = ModelInfo(id: "test/flash", modelType: "qwen4_exp", sizeBytes: 1, estimatedMemoryGb: 60)
        #expect(Qwen4TruthfulListing.filter([flash], capacity: Self.capacity(free: 10), enabled: true).models == [flash])
    }

    @Test func aBigMacListsQwen4() {
        let listing = Qwen4TruthfulListing.filter([Self.qwen4], capacity: Self.capacity(free: 39.36), enabled: true)
        #expect(listing.models == [Self.qwen4])
        #expect(listing.decisions.first?.advertised == true)
        #expect(listing.decisions.first?.line.contains("advertised: it needs 39.4 GB") == true)
    }

    /// A loaded Qwen4 is always listed; before the first memory sample the
    /// listing is today's.
    @Test func aLoadedQwen4IsListedAndNoSampleKeepsTodaysListing() {
        let loaded = Qwen4TruthfulListing.filter([Self.qwen4], capacity: Self.capacity(free: 0, loaded: [Self.qwen4.id]),
                                                 enabled: true)
        #expect(loaded.models == [Self.qwen4])
        #expect(loaded.decisions.first?.line.contains("loaded on this Mac") == true)
        let unsampled = Qwen4TruthfulListing.filter([Self.qwen4], capacity: nil, enabled: true)
        #expect(unsampled.models == [Self.qwen4])
    }

    /// Free-for-load credits an idle resident model as reclaimable: the same
    /// Mac that can't load Qwen4 with nothing to unload can when an idle model
    /// would unload for it.
    @Test func idleResidentModelsAreCreditedAsReclaimable() {
        let gib: UInt64 = 1 << 30
        let total = 64 * gib, reserve = 6 * gib + gib / 2
        let withIdleResident = ModelLoadAdmission.maxLoadableWeightGb(
            totalBytes: total, systemAvailableBytes: 24 * gib, mlxUsedBytes: 30 * gib, reserveBytes: reserve,
            headroomGb: 6.5)
        let nothingReclaimable = ModelLoadAdmission.maxLoadableWeightGb(
            totalBytes: total, systemAvailableBytes: 24 * gib, mlxUsedBytes: 0, reserveBytes: reserve, headroomGb: 6.5)
        #expect(withIdleResident >= Self.qwen4.estimatedMemoryGb)
        #expect(nothingReclaimable < Self.qwen4.estimatedMemoryGb)
        #expect(Qwen4TruthfulListing.filter([Self.qwen4], capacity: Self.capacity(free: withIdleResident),
                                            enabled: true).models == [Self.qwen4])
        #expect(Qwen4TruthfulListing.filter([Self.qwen4], capacity: Self.capacity(free: nothingReclaimable),
                                            enabled: true).models.isEmpty)
    }

    /// What a registration carries, read from the latest heartbeat capacity
    /// on every (re)connect.
    @Test func aRegistrationCarriesWhatThisMacCanLoad() async {
        let state = ProviderState()
        state.backendCapacity = Self.capacity(free: 31.1)
        let client = CoordinatorClient(
            config: CoordinatorClientConfig(
                url: "ws://127.0.0.1:1/ignored",
                hardware: HardwareInfo(
                    machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
                    memoryGb: 64, memoryAvailableGb: 60, cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                    gpuCores: 40, memoryBandwidthGbs: 546),
                models: [Self.qwen4, Self.other], backendName: "mlx-swift", heartbeatInterval: 60,
                publicKey: NodeKeyPair.generate().publicKeyBase64),
            stats: AtomicProviderStats(), state: state)
        let small = await Qwen4TruthfulListing.$override.withValue(true) { await client.registrationModels() }
        #expect(small.map(\.id) == [Self.other.id])
        let switchedOff = await Qwen4TruthfulListing.$override.withValue(false) { await client.registrationModels() }
        #expect(switchedOff.map(\.id) == [Self.qwen4.id, Self.other.id])
        state.backendCapacity = Self.capacity(free: 50)
        let roomy = await Qwen4TruthfulListing.$override.withValue(true) { await client.registrationModels() }
        #expect(roomy.map(\.id) == [Self.qwen4.id, Self.other.id])
    }

    /// The decision reaches the serve log: stderr through swift-log, not only
    /// the unified log.
    @Test func theDecisionIsLoggedOnStderr() {
        #expect(Qwen4TruthfulListing.logger.label == "darkbloom.Qwen4TruthfulListing")
        // The startup preload's lines (a skip for memory with its figures) reach it too.
        #expect(Qwen4TruthfulListing.preloadLogger.label == "darkbloom.StartupPreload")
        Qwen4TruthfulListing.$override.withValue(false) { Qwen4TruthfulListing.mirrorPreloadLine("x") }
        let key = Qwen4TruthfulListing.environmentKey
        #expect(key == "DARKBLOOM_QWEN4_TRUTHFUL_LISTING")
        #expect(Qwen4TruthfulListing.isEnabled([:]))
        for off in ["0", "false", " OFF ", "no"] { #expect(!Qwen4TruthfulListing.isEnabled([key: off]), "\(off)") }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }
}
