// Copyright © 2026 Eigen Labs.

import Foundation
import Testing

@testable import ProviderCore

private func hardware(_ family: ChipFamily, _ tier: ChipTier, memoryGb: UInt64 = 512) -> HardwareInfo {
    HardwareInfo(
        machineModel: "test", chipName: "Apple \(family.rawValue) \(tier.rawValue)",
        chipFamily: family, chipTier: tier, memoryGb: memoryGb, memoryAvailableGb: min(memoryGb, 500),
        cpuCores: CpuCores(total: 32, performance: 24, efficiency: 8),
        gpuCores: 80, memoryBandwidthGbs: 800)
}

private final class Reads: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func read(_ name: String?) -> String? {
        lock.withLock { count += 1 }
        return name
    }
    var total: Int { lock.withLock { count } }
}

/// Muse Glimmer 30B runs locally on any Apple Silicon Mac with at least 48 GiB
/// unified memory (reporting `muse_glimmer_v1`) and is never advertised to the
/// Darkbloom coordinator pool.
@Suite("Muse Glimmer hardware requirement")
struct MuseGlimmerHardwareRequirementTests {
    private static let catalogID = MuseGlimmerModelPolicy.catalogModelID

    private static func detect(_ hardware: HardwareInfo) -> Set<ProviderRuntimeCapability> {
        ProviderRuntimeCapabilityDetector.detectPrepared(
            hardware: hardware, boundMetallibHash: "abc", naxAvailable: { true })
    }

    @Test("the capability is reported on any Apple Silicon Mac with at least 48 GiB")
    func capabilityOnAppleSilicon48GiB() {
        #expect(ProviderRuntimeCapability.museGlimmer.rawValue == "muse_glimmer_v1")
        #expect(MuseGlimmerHardwareRequirement.minimumMemoryGiB == 48)
        for (family, tier, memory) in [
            (ChipFamily.m1, ChipTier.max, UInt64(64)),
            (.m2, .ultra, 192),
            (.m3, .max, 48),
            (.m4, .max, 48),
            (.m4, .max, 128),
            (.m5, .pro, 48),
            (.m5, .max, 48),
            (.m5, .ultra, 512),
            (.m6, .max, 64),
        ] {
            #expect(Self.detect(hardware(family, tier, memoryGb: memory)).contains(.museGlimmer),
                    "\(family) \(tier) \(memory) GiB")
        }
        // Macs below the 48 GiB floor or with an unknown chip family fail closed.
        for lowMemory in [16 as UInt64, 32, 36, 47] {
            #expect(!Self.detect(hardware(.m4, .max, memoryGb: lowMemory)).contains(.museGlimmer), "\(lowMemory) GiB")
            #expect(!Self.detect(hardware(.m5, .max, memoryGb: lowMemory)).contains(.museGlimmer), "\(lowMemory) GiB")
        }
        #expect(!Self.detect(hardware(.unknown, .unknown, memoryGb: 128)).contains(.museGlimmer))
        // GLM's own gate is unchanged beside it.
        #expect(Self.detect(hardware(.m5, .ultra, memoryGb: 512))
            == [.appleM5, .mlxNAX, .modelRevisions, .cachePolicy, .glm5Next, .museGlimmer])
        #expect(Self.detect(hardware(.m4, .max, memoryGb: 48))
            == [.mlxNAX, .modelRevisions, .cachePolicy, .museGlimmer])
    }

    @Test("the refusal names the requirement, 48 GB floor, and this Mac")
    func refusalReason() {
        #expect(MuseGlimmerHardwareRequirement.refusal(hardware: hardware(.m4, .max, memoryGb: 48)) == nil)
        #expect(MuseGlimmerHardwareRequirement.refusal(hardware: hardware(.m5, .max, memoryGb: 48)) == nil)
        #expect(MuseGlimmerHardwareRequirement.refusal(hardware: hardware(.m4, .max, memoryGb: 32))
            == "Muse Glimmer 30B requires an Apple Silicon Mac with at least 48 GB unified memory; this Mac is M4 Max with 32 GB")
        #expect(MuseGlimmerHardwareRequirement.refusal(hardware: hardware(.m5, .base, memoryGb: 36))
            == "Muse Glimmer 30B requires an Apple Silicon Mac with at least 48 GB unified memory; this Mac is M5 with 36 GB")
        #expect(MuseGlimmerHardwareRequirement.refusal(hardware: hardware(.unknown, .unknown, memoryGb: 128))
            == "Muse Glimmer 30B requires an Apple Silicon Mac with at least 48 GB unified memory; this Mac is Unknown with 128 GB")
    }

    @Test("all Muse identities require muse_glimmer_v1 locally and are excluded from network serving; lookalikes do not")
    func embeddedRule() throws {
        for id in [
            MuseGlimmerModelPolicy.catalogModelID,
            MuseGlimmerModelPolicy.localModelID,
            MuseGlimmerModelPolicy.eigenLabsModelID,
        ] {
            #expect(ModelRuntimeRequirements.requiredCapabilities(for: id) == [.museGlimmer])
            // Below 48 GiB (no muse_glimmer_v1): ineligible even if M5 + NAX are present.
            #expect(!ModelRuntimeRequirements.isEligible(
                modelID: id, catalogRequirements: [], available: [.appleM5, .mlxNAX, .modelRevisions, .glm5Next]))
            // Any Apple Silicon Mac >= 48 GiB (muse_glimmer_v1 without M5 or NAX) is eligible locally.
            #expect(ModelRuntimeRequirements.isEligible(modelID: id, available: [.museGlimmer]))
            // Local-only models are never eligible for coordinator/network serving even with all capabilities.
            #expect(ModelRuntimeRequirements.isLocalOnly(modelID: id))
            #expect(!ModelRuntimeRequirements.isNetworkEligible(
                modelID: id, available: [.appleM5, .mlxNAX, .modelRevisions, .cachePolicy, .museGlimmer]))
            do {
                try ModelRuntimeRequirements.requireEligible(modelID: id, available: [.appleM5, .mlxNAX])
                Issue.record("expected the typed ineligibility")
            } catch let error as ModelRuntimeIneligibleError {
                #expect(error.eligibility.missing == [.museGlimmer])
                let message = try #require(error.errorDescription)
                #expect(message.contains(ModelRuntimeIneligibleError.permanentFailureMarker))
                #expect(message.hasSuffix("missing runtime capabilities [muse_glimmer_v1] (it requires an Apple Silicon Mac with at least 48 GB unified memory)"))
            }
        }
        // Catalog entries with metadata.local_only == true are also local-only and excluded from network serving.
        let localOnlyEntry = CatalogModel(
            id: "org/local-only-model", s3Name: "local-only", displayName: "Local Only",
            sizeGb: 10, metadata: ["local_only": .bool(true)])
        #expect(localOnlyEntry.isLocalOnly)
        #expect(ModelRuntimeRequirements.isLocalOnly(modelID: localOnlyEntry.id, catalogEntry: localOnlyEntry))
        #expect(ModelRuntimeRequirements.isEligible(modelID: localOnlyEntry.id, available: []))
        #expect(!ModelRuntimeRequirements.isNetworkEligible(
            modelID: localOnlyEntry.id, catalogEntry: localOnlyEntry, available: [.museGlimmer]))

        for id in ["muse-glimmer-30b-r2", "Muse-Glimmer-30B", "nvidia/Muse-Glimmer-30B-NVFP4-r2"] {
            #expect(ModelRuntimeRequirements.requiredCapabilities(for: id).isEmpty, "\(id)")
            // Passing the muse_glimmer architecture type gates future/renamed model IDs on >= 48 GiB too.
            #expect(ModelRuntimeRequirements.requiredCapabilities(
                for: id, modelType: MuseGlimmerModelPolicy.modelType) == [.museGlimmer], "\(id)")
            #expect(!ModelRuntimeRequirements.isEligible(
                modelID: id, modelType: MuseGlimmerModelPolicy.modelType, available: [.appleM5, .mlxNAX]))
            #expect(ModelRuntimeRequirements.isEligible(
                modelID: id, modelType: MuseGlimmerModelPolicy.modelType, available: [.museGlimmer]))
            #expect(!ModelRuntimeRequirements.isNetworkEligible(
                modelID: id, modelType: MuseGlimmerModelPolicy.modelType, available: [.appleM5, .mlxNAX, .museGlimmer]))
            #expect(ModelRuntimeRequirements.requiredCapabilities(for: id, modelType: "llama").isEmpty, "\(id)")
        }
        // Other models' messages are unchanged.
        let qwen = ModelRuntimeIneligibleError(eligibility: ModelRuntimeRequirements.evaluate(
            modelID: ModelRuntimeRequirements.qwen38ConcreteModelID, available: []))
        #expect(qwen.errorDescription?.hasSuffix("[apple_m5, mlx_nax]") == true)
        #expect(ProviderCapabilityLabels.label(for: .museGlimmer) == "Apple Silicon with 48 GB")
        #expect(ModelRequirementLine.lines(modelID: Self.catalogID, catalogRequirements: nil, available: [.appleM5])
            == ["requires: Apple Silicon with 48 GB",
                "not eligible on this machine (missing: muse_glimmer_v1)"])
    }

    private static func model(_ id: String = catalogID) -> ModelInfo {
        ModelInfo(id: id, modelType: MuseGlimmerModelPolicy.modelType, sizeBytes: 1_000_000, estimatedMemoryGb: 1)
    }

    private static let config = ProviderConfig(
        provider: ProviderSettings(name: "muse-gate", memoryReserveGB: 1),
        backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 1),
        coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60))

    @Test("standalone advertises Muse Glimmer on >= 48 GiB; provider loop and coordinator registration never advertise it")
    func advertisement() async throws {
        for (capabilities, standaloneAdvertised) in [
            (Set<ProviderRuntimeCapability>([.appleM5, .mlxNAX, .modelRevisions]), false),
            ([.modelRevisions, .museGlimmer], true),
            ([.appleM5, .mlxNAX, .modelRevisions, .museGlimmer], true),
        ] {
            let loop = try ProviderLoop(
                config: ProviderLoopConfig(
                    coordinatorURL: "ws://127.0.0.1:0", hardware: hardware(.m4, .max, memoryGb: 48),
                    models: [Self.model()], config: Self.config,
                    runtimeCapabilities: capabilities, autopilotInventory: [Self.model()]),
                attestationSigner: nil)
            // ProviderLoop never advertises local-only Muse Glimmer to the coordinator pool.
            #expect(await loop.isModelAdvertised(Self.catalogID) == false)

            let coordConfig = CoordinatorClientConfig(
                url: "ws://127.0.0.1:0", hardware: hardware(.m4, .max, memoryGb: 48),
                models: [Self.model()], backendName: "mlx-swift",
                runtimeCapabilities: capabilities, autopilotInventory: [Self.model()])
            guard case .register(let register) = CoordinatorClientCodec.registrationMessage(from: coordConfig) else {
                Issue.record("expected register message")
                return
            }
            #expect(register.models.isEmpty)
            #expect(register.autopilotInventory?.isEmpty ?? true)

            let standalone = StandaloneServer(
                config: StandaloneServerConfig(runtimeCapabilities: capabilities),
                models: [Self.model(), Self.model(MuseGlimmerModelPolicy.eigenLabsModelID)])
            #expect(Set(await standalone.advertisedModelIds()) == (standaloneAdvertised
                ? Set([Self.catalogID, MuseGlimmerModelPolicy.eigenLabsModelID])
                : []))
        }
    }

    @Test("without the capability or on the network loop a load is refused before any disk or loader work")
    func loadRefusal() async throws {
        let config = Self.config
        let work = Reads()
        let loop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0", hardware: hardware(.m4, .max, memoryGb: 32),
                models: [Self.model()], config: config, runtimeCapabilities: [.modelRevisions]),
            attestationSigner: nil,
            beforeModelLoad: { _ in _ = work.read(nil) })
        do {
            try await loop.ensureModelLoaded(modelId: Self.catalogID)
            Issue.record("expected the typed ineligibility")
        } catch let error as ModelRuntimeIneligibleError {
            #expect(error.eligibility.missing == [.museGlimmer])
        }
        #expect(work.total == 0)

        // Even with muse_glimmer_v1 on a 64 GiB Mac, ProviderLoop refuses loading a local-only model.
        let qualifiedLoop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0", hardware: hardware(.m4, .max, memoryGb: 64),
                models: [Self.model()], config: config, runtimeCapabilities: [.modelRevisions, .museGlimmer]),
            attestationSigner: nil,
            beforeModelLoad: { _ in _ = work.read(nil) })
        do {
            try await qualifiedLoop.ensureModelLoaded(modelId: Self.catalogID)
            Issue.record("expected local-only refusal")
        } catch InferenceError.modelLoadFailed(let reason) {
            #expect(reason == "model_local_only")
        }
        #expect(work.total == 0)
    }

    @Test("generic non-Muse metadata.local_only catalog model is blocked from network registration, switch, loading, and Autopilot")
    func genericLocalOnlyCatalogModelNetworkIsolation() async throws {
        let genericID = "org/generic-local-only"
        let genericInfo = ModelInfo(
            id: genericID,
            modelType: "gpt_oss",
            sizeBytes: 1_000_000,
            estimatedMemoryGb: 2,
            weightHash: "sha256:generic-local-only")
        let catalogEntry = CatalogModel(
            id: genericID,
            s3Name: "generic-local-only",
            displayName: "Generic Local Only",
            modelType: "text",
            sizeGb: 2,
            minRamGb: 8,
            metadata: ["local_only": .bool(true)])
        let networkEntry = CatalogModel(
            id: "org/network-model",
            s3Name: "network-model",
            displayName: "Network Model",
            modelType: "text",
            sizeGb: 2,
            minRamGb: 8)

        // 1. LocalOnlyCatalogStore extracts and round-trips generic local_only IDs.
        let extracted = LocalOnlyCatalogStore.localOnlyModelIDs(from: [catalogEntry, networkEntry])
        #expect(extracted == [genericID])

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-only-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        LocalOnlyCatalogStore.write(extracted, to: tempDir)
        #expect(LocalOnlyCatalogStore.read(from: tempDir) == [genericID])

        // 2. ProviderLoop never advertises it and refuses ensureModelLoaded before any disk/loader work.
        let work = Reads()
        let loop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0",
                hardware: hardware(.m4, .max, memoryGb: 64),
                models: [genericInfo],
                config: Self.config,
                runtimeCapabilities: [.modelRevisions],
                autopilotInventory: [genericInfo],
                localOnlyModelIDs: extracted),
            attestationSigner: nil,
            beforeModelLoad: { _ in _ = work.read(nil) })
        #expect(await loop.isModelAdvertised(genericID) == false)
        do {
            try await loop.ensureModelLoaded(modelId: genericID)
            Issue.record("expected model_local_only refusal")
        } catch InferenceError.modelLoadFailed(let reason) {
            #expect(reason == "model_local_only")
        }
        #expect(work.total == 0)

        // 3. CoordinatorClientCodec.registrationMessage excludes it from models and autopilotInventory.
        let coordConfig = CoordinatorClientConfig(
            url: "ws://127.0.0.1:0",
            hardware: hardware(.m4, .max, memoryGb: 64),
            models: [genericInfo],
            backendName: "mlx-swift",
            runtimeCapabilities: [.modelRevisions],
            autopilotInventory: [genericInfo],
            localOnlyModelIDs: extracted)
        guard case .register(let register) = CoordinatorClientCodec.registrationMessage(from: coordConfig) else {
            Issue.record("expected register message")
            return
        }
        #expect(register.models.isEmpty)
        #expect(register.autopilotInventory?.isEmpty ?? true)

        // 4. ProviderModelSwitchValidation.scan refuses it before touching disk.
        #expect(throws: ModelSelectionFailure.self) {
            _ = try ProviderModelSwitchValidation.scan(
                [genericID],
                capabilities: [.modelRevisions],
                localOnlyModelIDs: extracted,
                resolveSnapshot: { _ in
                    Issue.record("should refuse local-only model before snapshot lookup")
                    return nil
                },
                hashSnapshot: { _, _ in nil })
        }

        // 5. AutopilotBuildEligibility and AutopilotStartInventory (online & offline cached) exclude it.
        #expect(!AutopilotBuildEligibility.catalogAllows(
            catalogEntry, memoryGb: 64, runtimeCapabilities: [.modelRevisions]))

        let settings = ModelAutopilotSettings(enabled: true, selectedModels: [genericID])
        let onlineInventory = AutopilotStartInventory(
            settings: settings,
            catalog: [catalogEntry, networkEntry],
            recordedDownloads: [genericID: "sha256:generic-local-only"],
            memoryGb: 64,
            runtimeCapabilities: [.modelRevisions])
        #expect(!onlineInventory.isCandidate(genericInfo))

        let offlineInventory = AutopilotStartInventory(
            settings: settings,
            catalog: nil,
            recordedDownloads: [genericID: "sha256:generic-local-only"],
            memoryGb: 64,
            runtimeCapabilities: [.modelRevisions],
            localOnlyModelIDs: extracted)
        #expect(!offlineInventory.isCandidate(genericInfo))
    }
}
