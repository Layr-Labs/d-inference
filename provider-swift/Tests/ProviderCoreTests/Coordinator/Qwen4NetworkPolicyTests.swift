// Copyright © 2026 Eigen Labs.
import Foundation
import Testing
@testable import ProviderCore

/// `Qwen4NetworkPolicy`: Qwen4-35B-A3B is offered to the network only from an
/// M5 Max / M5 Ultra with 96 GB or more, and served there at most up to the
/// chip's ceiling at once. Keyed on the model TYPE; local use is never limited.
@Suite("Qwen4 network policy: tier gate, ceiling, edge counter")
struct Qwen4NetworkPolicyTests {
    static let qwen4 = ModelInfo(id: "test/qwen4-a3b", modelType: "qwen4_moe", sizeBytes: 1, estimatedMemoryGb: 39.36)
    static let qwen4Text = ModelInfo(id: "test/qwen4-a3b-text", modelType: "qwen4_moe_text", sizeBytes: 1,
                                     estimatedMemoryGb: 39.36)
    /// Production's Qwen 3.6 35B-A3B (its catalog id, its model type).
    static let qwen36 = ModelInfo(id: "qwen3.6-35b-a3b-vl-mtp-mxfp8", modelType: "qwen3_5_moe", sizeBytes: 1,
                                  estimatedMemoryGb: 40)
    /// Flash-Next.
    static let flashNext = ModelInfo(id: "qwen3.8-flash-next", modelType: "qwen4_exp", sizeBytes: 1, estimatedMemoryGb: 20)
    static let gib: UInt64 = 1024 * 1024 * 1024

    // MARK: Tier gate

    @Test func onlyM5MaxAndUltraWith96GBQualify() {
        let t = Qwen4NetworkPolicy.Tiers.maxAndUltra
        #expect(Qwen4NetworkPolicy.minimumMemoryGb == 96)
        #expect(Qwen4NetworkPolicy.qualifies(family: .m5, tier: .max, memoryGb: 96, tiers: t))
        #expect(Qwen4NetworkPolicy.qualifies(family: .m5, tier: .max, memoryGb: 128, tiers: t))
        #expect(Qwen4NetworkPolicy.qualifies(family: .m5, tier: .ultra, memoryGb: 256, tiers: t))
        // A 64 GB M5 Max no longer qualifies.
        #expect(!Qwen4NetworkPolicy.qualifies(family: .m5, tier: .max, memoryGb: 64, tiers: t))
        #expect(!Qwen4NetworkPolicy.qualifies(family: .m5, tier: .pro, memoryGb: 96, tiers: t))
        #expect(!Qwen4NetworkPolicy.qualifies(family: .m4, tier: .max, memoryGb: 128, tiers: t))
        #expect(!Qwen4NetworkPolicy.qualifies(family: .m5, tier: .max, memoryGb: 48, tiers: t))
        #expect(!Qwen4NetworkPolicy.qualifies(family: nil, tier: nil, memoryGb: nil, tiers: t))
        #expect(!Qwen4NetworkPolicy.qualifies(family: .unknown, tier: .unknown, memoryGb: 128, tiers: t))
    }

    /// The boundary, in the provider's own unit (`hw.memsize / 2^30`, an integer).
    @Test func ninetySixGiBQualifiesAndOneByteLessDoesNot() {
        let t = Qwen4NetworkPolicy.Tiers.maxAndUltra
        #expect(Qwen4NetworkPolicy.qualifies(family: .m5, tier: .max, memoryGb: (96 * Self.gib) / Self.gib, tiers: t))
        #expect(!Qwen4NetworkPolicy.qualifies(family: .m5, tier: .max, memoryGb: (96 * Self.gib - 1) / Self.gib, tiers: t))
    }

    @Test func theTierSwitchOnlyNarrows() {
        #expect(Qwen4NetworkPolicy.tiers(nil) == (.maxAndUltra, nil))
        #expect(Qwen4NetworkPolicy.tiers(" Ultra ") == (.ultraOnly, nil))
        for raw in ["any", "pro", "max,ultra,pro", "off", "0", "garbage"] {
            let parsed = Qwen4NetworkPolicy.tiers(raw)
            #expect(parsed.tiers == .maxAndUltra && parsed.rejected != nil, "\(raw)")
        }
        #expect(!Qwen4NetworkPolicy.qualifies(family: .m5, tier: .max, memoryGb: 128, tiers: .ultraOnly))
        #expect(Qwen4NetworkPolicy.qualifies(family: .m5, tier: .ultra, memoryGb: 128, tiers: .ultraOnly))
    }

    @Test func aMacThatDoesNotQualifyNeverListsQwen4AndEveryOtherModelIsUnchanged() {
        let models = [Self.qwen4, Self.qwen4Text, Self.qwen36, Self.flashNext]
        #expect(Qwen4NetworkPolicy.advertisable(models, qualifies: false, pinsMemoryResidency: false, memoryGb: 128).map(\.id)
            == [Self.qwen36.id, Self.flashNext.id])
        #expect(Qwen4NetworkPolicy.advertisable(models, qualifies: true, pinsMemoryResidency: false, memoryGb: 128).map(\.id)
            == models.map(\.id))
    }

    // MARK: Flash-Next with its n-gram table in memory

    /// The owned Flash-Next build quoted with its n-gram table resident: about
    /// 99 GiB of weights (69.2 GiB plus the 29.8 GiB table) at the scanner's
    /// ordinary 1.2 padding, as a release network start quotes it.
    static let flashNextInMemory = ModelInfo(
        id: Qwen4ModelIdentity.registryModelID, modelType: "qwen4_exp", sizeBytes: 99 * gib, estimatedMemoryGb: 118.8)

    /// A release build offers Flash-Next only on a Mac whose load budget (the
    /// memory cap less the activation floor and minimum KV) holds its
    /// memory-resident quote: Ultra Macs, not a 128 GB Max.
    @Test func releaseNetworkServingOffersFlashNextOnlyWhereItsMemoryResidentQuoteFits() {
        let model = Self.flashNextInMemory
        for memoryGb in [192.0, 256, 512] {
            #expect(AutopilotBuildEligibility.fitsLoadBudget(sizeGb: model.estimatedMemoryGb, memoryGb: memoryGb,
                                                             modelIDs: [model.id]), "\(memoryGb)")
            #expect(Qwen4NetworkPolicy.flashNextWithheldReason(model, pinsMemoryResidency: true, memoryGb: memoryGb) == nil,
                    "\(memoryGb)")
            #expect(Qwen4NetworkPolicy.advertisable([model, Self.qwen36], qualifies: true, pinsMemoryResidency: true,
                                                    memoryGb: memoryGb).map(\.id) == [model.id, Self.qwen36.id], "\(memoryGb)")
        }
        for memoryGb in [128.0, 96, 64] {
            let reason = Qwen4NetworkPolicy.flashNextWithheldReason(model, pinsMemoryResidency: true, memoryGb: memoryGb)
            #expect(reason?.contains("needs 118.8 GB with its n-gram table in memory") == true, "\(memoryGb)")
            #expect(Qwen4NetworkPolicy.advertisable([model, Self.qwen36], qualifies: true, pinsMemoryResidency: true,
                                                    memoryGb: memoryGb).map(\.id) == [Self.qwen36.id], "\(memoryGb)")
        }
        // 128 GB: a 115.2 GB cap less the 5.5 GB activation floor and 1 GB of KV.
        let reason = Qwen4NetworkPolicy.flashNextWithheldReason(model, pinsMemoryResidency: true, memoryGb: 128)
        #expect(reason?.hasSuffix("more than this Mac's 108.7 GB load budget") == true, "\(reason ?? "nil")")
    }

    @Test func releaseNetworkServingChecksFlashNextByIDOrEitherType() {
        let byID = ModelInfo(id: Qwen4ModelIdentity.registryModelID, sizeBytes: 1, estimatedMemoryGb: 118.8)
        let byTextType = ModelInfo(id: "test/flash-next-text", modelType: " QWEN4_EXP_TEXT ", sizeBytes: 1,
                                   estimatedMemoryGb: 118.8)
        let byLegacyID = ModelInfo(id: Qwen4ModelIdentity.legacyModelID, sizeBytes: 1, estimatedMemoryGb: 118.8)
        let models = [Self.qwen4, Self.qwen4Text, Self.qwen36, byID, byTextType, byLegacyID]
        #expect(Qwen4NetworkPolicy.advertisable(models, qualifies: true, pinsMemoryResidency: true, memoryGb: 128).map(\.id)
            == [Self.qwen4.id, Self.qwen4Text.id, Self.qwen36.id])
        #expect(Qwen4NetworkPolicy.advertisable(models, qualifies: false, pinsMemoryResidency: true, memoryGb: 128).map(\.id)
            == [Self.qwen36.id])
        #expect(Qwen4NetworkPolicy.advertisable(models, qualifies: true, pinsMemoryResidency: true, memoryGb: 256).map(\.id)
            == models.map(\.id))
        #expect(Qwen4NetworkPolicy.isFlashNext(modelID: Qwen4ModelIdentity.legacyModelID, modelType: nil))
        #expect(!Qwen4NetworkPolicy.isFlashNext(modelID: nil, modelType: nil))
    }

    /// A row quoted with its table on SSD understates the memory a pinned
    /// network start loads it into, so a release build never offers it, even
    /// where the memory-resident quote would fit. A debug build (no pin) and
    /// every other model are unchanged.
    @Test func aFlashNextRowQuotedForSSDOffloadIsNotOfferedWhereMemoryIsPinned() {
        let ssdQuoted = ModelInfo(id: Qwen4ModelIdentity.registryModelID, modelType: "qwen4_exp", sizeBytes: 99 * Self.gib,
                                  estimatedMemoryGb: 75.026, ssdOffloadedWeightBytes: 32_000_153_600,
                                  nativeLoadTransientBytes: 6 * Self.gib)
        let reason = Qwen4NetworkPolicy.flashNextWithheldReason(ssdQuoted, pinsMemoryResidency: true, memoryGb: 512)
        #expect(reason?.contains("32000153600 bytes of its n-gram table on SSD") == true, "\(reason ?? "nil")")
        #expect(Qwen4NetworkPolicy.flashNextWithheldReason(ssdQuoted, pinsMemoryResidency: false, memoryGb: 128) == nil)
        #expect(Qwen4NetworkPolicy.flashNextWithheldReason(Self.flashNextInMemory, pinsMemoryResidency: false, memoryGb: 64)
            == nil)
        for other in [Self.qwen4, Self.qwen4Text, Self.qwen36] {
            #expect(Qwen4NetworkPolicy.flashNextWithheldReason(other, pinsMemoryResidency: true, memoryGb: 16) == nil,
                    "\(other.id)")
        }
        // This process's decision follows the build: a debug build pins nothing.
        if !ServiceLaunchCheck.enforcedInThisBuild {
            #expect(Qwen4NetworkPolicy.flashNextWithheldReason(ssdQuoted) == nil)
        }
    }

    /// Every outbound model list goes through the codec's one choke point; the
    /// old truthful-listing switch has no say over the tier gate.
    @Test func everyOutboundModelListDropsQwen4OnAMacThatDoesNotQualify() {
        Qwen4TruthfulListing.$override.withValue(false) {
            Qwen4NetworkPolicy.$qualifiesOverride.withValue(false) {
                let models = [Self.qwen4, Self.qwen36]
                let update = Self.listedIDs(.modelsUpdate(models: models))
                let replace = Self.listedIDs(.modelsReplace(requestId: "r", drainID: "d", models: models,
                                                           validateOnly: false))
                #expect(update == [Self.qwen36.id])
                #expect(replace == [Self.qwen36.id])
            }
        }
    }

    // MARK: Ceiling

    @Test func theCeilingIsTwoOnMaxAndFourOnUltraAndNothingElse() {
        #expect(Qwen4NetworkPolicy.baseCeiling(tier: .max) == 2)
        #expect(Qwen4NetworkPolicy.baseCeiling(tier: .ultra) == 4)
        #expect(Qwen4NetworkPolicy.baseCeiling(tier: .pro) == nil)
        #expect(Qwen4NetworkPolicy.baseCeiling(tier: nil) == nil)
    }

    @Test func theConcurrencySwitchOnlyLowersAndRejectsOutOfRange() {
        #expect(Qwen4NetworkPolicy.ceiling(nil, base: 4).ceiling == .init(limit: 4, counterOn: true))
        #expect(Qwen4NetworkPolicy.ceiling("3", base: 4).ceiling == .init(limit: 3, counterOn: true))
        #expect(Qwen4NetworkPolicy.ceiling("1", base: 2).ceiling == .init(limit: 1, counterOn: true))
        let off = Qwen4NetworkPolicy.ceiling("off", base: 2)
        #expect(off.ceiling == .init(limit: 2, counterOn: false) && off.rejected == nil)
        for raw in ["0", "3", "-1", "8", "two", "on"] {
            let parsed = Qwen4NetworkPolicy.ceiling(raw, base: 2)
            #expect(parsed.ceiling == .init(limit: 2, counterOn: true) && parsed.rejected != nil, "\(raw)")
        }
    }

    @Test func theAdvertisedValueNeverExceedsTheCeilingAndOtherTypesAreUnchanged() {
        let ultra = Qwen4NetworkPolicy.Ceiling(limit: 4, counterOn: true)
        let off = Qwen4NetworkPolicy.Ceiling(limit: 4, counterOn: false)
        let idle = Qwen4NetworkPolicy.EdgeCounter()
        func adv(_ today: Int, _ type: String, _ c: Qwen4NetworkPolicy.Ceiling) -> Int {
            Qwen4NetworkPolicy.advertisedMaxConcurrency(today, modelType: type, modelId: "q", ceiling: c, edge: idle)
        }
        #expect(adv(8, "qwen4_moe", ultra) == 4)
        #expect(adv(3, "qwen4_moe_text", ultra) == 3)
        #expect(adv(8, "qwen4_moe", off) == 4)
        #expect(adv(8, "qwen3_5_moe", ultra) == 8)
        #expect(adv(8, "qwen4_exp", ultra) == 8)
    }

    /// -zZ136: the ceiling is per Mac across every Qwen4-type model.
    @Test func twoQwen4BuildsShareThePerMacCeiling() {
        let counter = Qwen4NetworkPolicy.EdgeCounter()
        let a = (0..<2).compactMap { _ in counter.tryAcquire(model: "qwen4-a", limit: 4) }
        let b = (0..<2).compactMap { _ in counter.tryAcquire(model: "qwen4-b", limit: 4) }
        #expect(a.count == 2 && b.count == 2)
        #expect(counter.total == 4)
        #expect(counter.tryAcquire(model: "qwen4-a", limit: 4) == nil)
        #expect(counter.tryAcquire(model: "qwen4-b", limit: 4) == nil)
        a[0].release()
        #expect(counter.tryAcquire(model: "qwen4-b", limit: 4) != nil)
    }

    /// Each Qwen4 row: its own network requests plus the Mac's shared slots left.
    @Test func eachRowAdvertisesItsOwnRequestsPlusTheSharedRemainder() {
        let counter = Qwen4NetworkPolicy.EdgeCounter()
        let ultra = Qwen4NetworkPolicy.Ceiling(limit: 4, counterOn: true)
        let held = [counter.tryAcquire(model: "qwen4-a", limit: 4), counter.tryAcquire(model: "qwen4-a", limit: 4),
                    counter.tryAcquire(model: "qwen4-b", limit: 4)].compactMap { $0 }
        #expect(held.count == 3)
        #expect(Qwen4NetworkPolicy.qwen4MaxConcurrency(8, modelId: "qwen4-a", ceiling: ultra, edge: counter) == 3)
        #expect(Qwen4NetworkPolicy.qwen4MaxConcurrency(8, modelId: "qwen4-b", ceiling: ultra, edge: counter) == 2)
        #expect(Qwen4NetworkPolicy.qwen4MaxConcurrency(1, modelId: "qwen4-b", ceiling: ultra, edge: counter) == 1)
        // 018P: a row whose shared slots are all taken by the other rows advertises 1, never 0.
        let more = counter.tryAcquire(model: "qwen4-a", limit: 4)
        #expect(more != nil && counter.total == 4)
        #expect(Qwen4NetworkPolicy.qwen4MaxConcurrency(8, modelId: "qwen4-c", ceiling: ultra, edge: counter) == 1)
        // Today's 0 (the slot can't serve now) stays 0.
        #expect(Qwen4NetworkPolicy.qwen4MaxConcurrency(0, modelId: "qwen4-c", ceiling: ultra, edge: counter) == 0)
        more?.release()
        held.forEach { $0.release() }
        #expect(Qwen4NetworkPolicy.qwen4MaxConcurrency(8, modelId: "qwen4-a", ceiling: ultra, edge: counter) == 4)
    }

    /// 018P (3): the registration on a Mac that does not qualify carries Qwen4
    /// in neither its models nor its autopilot inventory.
    @Test func theRegistrationOmitsQwen4FromModelsAndInventoryOnAMacThatDoesNotQualify() {
        var q4 = Self.qwen4; q4.weightHash = "aa"
        var q36 = Self.qwen36; q36.weightHash = "bb"
        var autopilot = ModelAutopilotSnapshot(enabled: true)
        autopilot.selectedModels = [q4.id, q36.id]
        let config = CoordinatorClientConfig(
            url: "wss://api.dev.darkbloom.dev/v1/providers/ws",
            hardware: HardwareInfo(machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
                                   memoryGb: 64, memoryAvailableGb: 60,
                                   cpuCores: .init(total: 16, performance: 12, efficiency: 4),
                                   gpuCores: 40, memoryBandwidthGbs: 546),
            models: [Self.qwen4, Self.qwen36], backendName: "mlx_swift_lm", publicKey: "cHVibGlj")
        Qwen4NetworkPolicy.$qualifiesOverride.withValue(false) {
            guard case .register(let r) = CoordinatorClientCodec.registrationMessage(
                from: config, modelAutopilot: autopilot, ordinaryServingModelIDs: [Self.qwen4.id, Self.qwen36.id],
                autopilotInventory: [q4, q36]) else { Issue.record("not a registration"); return }
            #expect(!r.models.contains { $0.id == Self.qwen4.id })
            #expect(r.models.contains { $0.id == Self.qwen36.id })
            #expect(!(r.autopilotInventory ?? []).contains { $0.id == q4.id })
        }
        Qwen4NetworkPolicy.$qualifiesOverride.withValue(true) {
            guard case .register(let r) = CoordinatorClientCodec.registrationMessage(from: config) else {
                Issue.record("not a registration"); return
            }
            #expect(r.models.contains { $0.id == Self.qwen4.id })
        }
    }

    /// SEC-LEAD / 018P (2): the REAL Qwen4-35B-A3B artifact's model types, read by
    /// the provider's production config parser, are the gated type. The fixture
    /// carries only the artifact's two `model_type` fields (its config.json,
    /// sha256 bdbe3b2d…, as listed in the 2026-12-04-r2 manifest).
    @Test func theRealArtifactsConfigReadsAsTheGatedType() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qwen4-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("config.json")
        try Data(#"{"model_type": "qwen4_moe", "text_config": {"model_type": "qwen4_moe_text"}}"#.utf8).write(to: path)
        let parsed = ModelScanner.parseConfigJSON(at: path)
        #expect(parsed.modelType == "qwen4_moe")
        #expect(Qwen4NetworkPolicy.governs(modelType: parsed.modelType))
        #expect(Qwen4NetworkPolicy.governs(modelType: "qwen4_moe_text"))
        let ceiling = Qwen4NetworkPolicy.Ceiling(limit: 4, counterOn: true)
        #expect(Qwen4NetworkPolicy.advertisedMaxConcurrency(8, modelType: parsed.modelType, modelId: "q",
                                                           ceiling: ceiling, edge: .init()) == 4)
        #expect(Qwen4NetworkPolicy.advertisable([ModelInfo(id: "q", modelType: parsed.modelType, sizeBytes: 1,
                                                           estimatedMemoryGb: 1)], qualifies: false).isEmpty)
    }

    // MARK: The coordinator edge

    @Test func simultaneousRequestsAdmitExactlyTheCeiling() async {
        let counter = Qwen4NetworkPolicy.EdgeCounter()
        let limit = 4
        let tickets = await withTaskGroup(of: Qwen4NetworkPolicy.Ticket?.self) { group in
            for _ in 0..<(limit + 3) { group.addTask { counter.tryAcquire(model: "q", limit: limit) } }
            var out: [Qwen4NetworkPolicy.Ticket] = []
            for await ticket in group { if let ticket { out.append(ticket) } }
            return out
        }
        #expect(tickets.count == limit)
        #expect(counter.count("q") == limit)
        tickets.forEach { $0.release() }
        #expect(counter.count("q") == 0)
    }

    @Test func backToBackAtTheCeilingIsNeverRefused() {
        let counter = Qwen4NetworkPolicy.EdgeCounter()
        for _ in 0..<50 {
            let held = (0..<2).compactMap { _ in counter.tryAcquire(model: "q", limit: 2) }
            #expect(held.count == 2)
            #expect(counter.tryAcquire(model: "q", limit: 2) == nil)
            held.forEach { $0.release() }
        }
        #expect(counter.count("q") == 0)
    }

    @Test func aDoubleReleaseDecrementsOnce() {
        let counter = Qwen4NetworkPolicy.EdgeCounter()
        let a = counter.tryAcquire(model: "q", limit: 2)
        let b = counter.tryAcquire(model: "q", limit: 2)
        a?.release(); a?.release()
        #expect(counter.count("q") == 1)
        b?.release()
        #expect(counter.count("q") == 0)
    }

    @Test func onlyAnUnreleasedTicketIsReleasedAtDeinit() {
        let counter = Qwen4NetworkPolicy.EdgeCounter()
        do { _ = counter.tryAcquire(model: "q", limit: 2) }
        #expect(counter.count("q") == 0)
        do {
            let t = counter.tryAcquire(model: "q", limit: 2)
            t?.release()
        }
        #expect(counter.count("q") == 0)
    }

    /// One total per Mac across every Qwen4-type model (-zZ136); each model's share is kept for its row.
    @Test func everyQwen4ModelSharesTheMacsTotal() {
        let one = Qwen4NetworkPolicy.EdgeCounter()
        let held = one.tryAcquire(model: "a", limit: 1)
        #expect(held != nil)
        #expect(one.tryAcquire(model: "b", limit: 1) == nil, "limit 1: b is refused while a holds the Mac's slot")
        held?.release()
        #expect(one.total == 0)

        let counter = Qwen4NetworkPolicy.EdgeCounter()
        let a = counter.tryAcquire(model: "a", limit: 2)
        let b = counter.tryAcquire(model: "b", limit: 2)
        #expect(a != nil && b != nil, "limit 2: a and b are both admitted")
        #expect(counter.total == 2 && counter.count("a") == 1 && counter.count("b") == 1)
        #expect(counter.tryAcquire(model: "a", limit: 2) == nil, "a third is refused, for a")
        #expect(counter.tryAcquire(model: "c", limit: 2) == nil, "and for any other model")
        a?.release(); b?.release()
        #expect(counter.total == 0 && counter.count("a") == 0 && counter.count("b") == 0)
    }

    // MARK: The type, never an id

    @Test func theTypeDecidesNeverTheId() {
        #expect(Qwen4NetworkPolicy.governs(modelType: "qwen4_moe"))
        #expect(Qwen4NetworkPolicy.governs(modelType: " QWEN4_MOE_TEXT "))
        #expect(!Qwen4NetworkPolicy.governs(modelType: "qwen3_5_moe"))
        #expect(!Qwen4NetworkPolicy.governs(modelType: "qwen4_exp"))
        #expect(!Qwen4NetworkPolicy.governs(modelType: "qwen4_exp_text"))
        #expect(!Qwen4NetworkPolicy.governs(modelType: nil))
    }

    // MARK: The LaunchAgent

    @Test func theServiceCarriesOnlyTighteningValues() {
        #expect(Qwen4NetworkPolicy.passthrough(from: [Qwen4NetworkPolicy.tiersKey: "ultra"]) == [Qwen4NetworkPolicy.tiersKey: "ultra"])
        #expect(Qwen4NetworkPolicy.passthrough(from: [Qwen4NetworkPolicy.tiersKey: "any"]).isEmpty)
        #expect(Qwen4NetworkPolicy.passthrough(from: [Qwen4NetworkPolicy.concurrencyKey: "2"]) == [Qwen4NetworkPolicy.concurrencyKey: "2"])
        #expect(Qwen4NetworkPolicy.passthrough(from: [Qwen4NetworkPolicy.concurrencyKey: "off"]) == [Qwen4NetworkPolicy.concurrencyKey: "off"])
        #expect(Qwen4NetworkPolicy.passthrough(from: [Qwen4NetworkPolicy.concurrencyKey: "9"]).isEmpty)
        let env = LaunchAgent.passthroughEnvironment(from: [Qwen4NetworkPolicy.tiersKey: "ultra",
                                                            Qwen4NetworkPolicy.concurrencyKey: "any"])
        #expect(env[Qwen4NetworkPolicy.tiersKey] == "ultra" && env[Qwen4NetworkPolicy.concurrencyKey] == nil)
    }

    // MARK: Helpers

    static func listedIDs(_ outbound: OutboundMessage) -> [String] {
        switch CoordinatorClientCodec.providerMessage(for: outbound) {
        case .modelsUpdate(let message): return message.models.map(\.id)
        case .modelsReplace(let message): return message.models.map(\.id)
        default: return []
        }
    }
}
