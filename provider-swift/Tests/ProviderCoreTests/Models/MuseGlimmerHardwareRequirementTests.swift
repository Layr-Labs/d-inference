// Copyright © 2026 Eigen Labs.

import CryptoKit
import Foundation
import Testing

@testable import ProviderCore

private func hardware(_ family: ChipFamily, _ tier: ChipTier, memoryGb: UInt64 = 512, available: UInt64? = nil) -> HardwareInfo {
    HardwareInfo(
        machineModel: "test", chipName: "Apple \(family.rawValue) \(tier.rawValue)",
        chipFamily: family, chipTier: tier, memoryGb: memoryGb, memoryAvailableGb: available ?? min(memoryGb, 500),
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

private final class LocalOnlyMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handlers: [String: @Sendable (URLRequest) -> (Int, Data)] = [:]
    private nonisolated(unsafe) static var seenURLs: [String: [URL]] = [:]

    static func register(host: String, handler: @escaping @Sendable (URLRequest) -> (Int, Data)) {
        lock.withLock {
            handlers[host] = handler
            seenURLs[host] = []
        }
    }

    static func unregister(host: String) {
        lock.withLock {
            handlers.removeValue(forKey: host)
            seenURLs.removeValue(forKey: host)
        }
    }

    static func requests(host: String) -> [URL] {
        lock.withLock { seenURLs[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { handlers[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler = Self.lock.withLock { () -> (@Sendable (URLRequest) -> (Int, Data))? in
            Self.seenURLs[host, default: []].append(url)
            return Self.handlers[host]
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func aggregateSHA256Hex(_ files: [(String, Data)]) -> String {
    var hasher = SHA256()
    for (_, data) in files.sorted(by: { $0.0 < $1.0 }) {
        hasher.update(data: Data(SHA256.hash(data: data)))
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Muse Glimmer 30B network serving (`muse_glimmer_v1`) stays strictly gated
/// to Apple M5 Ultra >=96 GiB + matching Metal device so non-M5-Ultra Macs
/// never fail coordinator attestation. Local-only execution uses the separate,
/// non-wire `MuseGlimmerLocalHardwareRequirement` (>=48 GiB Apple Silicon).
@Suite("Muse Glimmer hardware requirement")
struct MuseGlimmerHardwareRequirementTests {
    private static let catalogID = MuseGlimmerModelPolicy.catalogModelID

    private static func detect(
        _ hardware: HardwareInfo,
        metalDeviceName: @escaping () -> String? = { MuseGlimmerHardwareRequirement.metalDeviceName }
    ) -> Set<ProviderRuntimeCapability> {
        ProviderRuntimeCapabilityDetector.detectPrepared(
            hardware: hardware,
            boundMetallibHash: "abc",
            naxAvailable: { true },
            metalDeviceName: metalDeviceName)
    }

    @Test("negative attestation: muse_glimmer_v1 is reported strictly on Apple M5 Ultra >=96 GiB with matching Metal device")
    func capabilityStrictlyM5UltraAttestation() {
        #expect(ProviderRuntimeCapability.museGlimmer.rawValue == "muse_glimmer_v1")
        #expect(MuseGlimmerHardwareRequirement.minimumMemoryGiB == 96)
        #expect(MuseGlimmerLocalHardwareRequirement.minimumMemoryGiB == 48)
        #expect(MuseGlimmerLocalHardwareRequirement.refusal(hardware: hardware(.m4, .max, memoryGb: 48, available: 0)) != nil)

        // Qualifying M5 Ultra configs WITH matching Metal device name report muse_glimmer_v1.
        for memory: UInt64 in [96, 128, 256, 512] {
            #expect(Self.detect(hardware(.m5, .ultra, memoryGb: memory)).contains(.museGlimmer),
                    "M5 Ultra \(memory) GiB should report muse_glimmer_v1")
        }
        var expected: Set<ProviderRuntimeCapability> = [.appleM5, .mlxNAX, .modelRevisions, .cachePolicy, .glm5Next, .museGlimmer]
        if ModelDownloader.chunkDownloadsEnabled { expected.insert(.r2Chunks) }
        #expect(Self.detect(hardware(.m5, .ultra, memoryGb: 512)) == expected)

        // Non-M5-Ultra Macs (including 128 GiB M4 Max, 128/256 GiB M5 Max, 256 GiB M3 Ultra)
        // and M5 Ultra <96 GiB MUST NOT emit muse_glimmer_v1 on registration/attestation.
        for (family, tier, memory) in [
            (ChipFamily.m4, ChipTier.max, UInt64(128)),
            (.m4, .max, 48),
            (.m5, .max, 128),
            (.m5, .max, 256),
            (.m5, .pro, 64),
            (.m3, .ultra, 256),
            (.m2, .ultra, 192),
            (.m1, .ultra, 128),
            (.m5, .ultra, 64),
            (.m5, .ultra, 95),
            (.m6, .ultra, 512),
            (.unknown, .unknown, 512),
        ] {
            let caps = Self.detect(hardware(family, tier, memoryGb: memory))
            #expect(!caps.contains(.museGlimmer),
                    "non-qualifying \(family) \(tier) \(memory) GiB must NOT claim muse_glimmer_v1")
        }

        // M5 Ultra >=96 GiB with a mismatched or unavailable Metal device MUST NOT report muse_glimmer_v1.
        #expect(!Self.detect(hardware(.m5, .ultra, memoryGb: 128), metalDeviceName: { "Apple M5 Max" }).contains(.museGlimmer))
        #expect(!Self.detect(hardware(.m5, .ultra, memoryGb: 128), metalDeviceName: { nil }).contains(.museGlimmer))

        // Metal device is not probed when the hardware report already fails the M5 Ultra >=96 GiB check.
        let reads = Reads()
        let m4Refusal = MuseGlimmerHardwareRequirement.refusal(
            hardware: hardware(.m4, .max, memoryGb: 128),
            metalDeviceName: { reads.read(MuseGlimmerHardwareRequirement.metalDeviceName) })
        #expect(m4Refusal != nil)
        #expect(reads.total == 0)
    }

    @Test("separate local-only hardware requirement admits >=48 GiB Apple Silicon without emitting wire capabilities")
    func localOnlyHardwareRequirement() {
        for budget: UInt64 in [0, 1, 43, 44] {
            let device = hardware(.m4, .max, memoryGb: 48, available: budget)
            let refusal = MuseGlimmerLocalHardwareRequirement.refusal(hardware: device)
            #expect((refusal == nil) == (budget >= 44))
        }
        for (family, tier, memory) in [
            (ChipFamily.m1, ChipTier.max, UInt64(64)),
            (.m2, .ultra, 192),
            (.m3, .max, 48),
            (.m4, .max, 48),
            (.m4, .max, 128),
            (.m5, .pro, 48),
            (.m5, .max, 128),
            (.m5, .ultra, 512),
        ] {
            #expect(MuseGlimmerLocalHardwareRequirement.refusal(hardware: hardware(family, tier, memoryGb: memory)) == nil,
                    "\(family) \(tier) \(memory) GiB should pass local requirement")
        }
        #expect(MuseGlimmerLocalHardwareRequirement.refusal(hardware: hardware(.m4, .max, memoryGb: 32))
            == "Muse Glimmer 30B requires an Apple Silicon Mac with at least 48 GB unified memory; this Mac is M4 Max with 32 GB")
        #expect(MuseGlimmerLocalHardwareRequirement.refusal(hardware: hardware(.m5, .base, memoryGb: 36))
            == "Muse Glimmer 30B requires an Apple Silicon Mac with at least 48 GB unified memory; this Mac is M5 with 36 GB")
        #expect(MuseGlimmerLocalHardwareRequirement.refusal(hardware: hardware(.unknown, .unknown, memoryGb: 128))
            == "Muse Glimmer 30B requires an Apple Silicon Mac with at least 48 GB unified memory; this Mac is Unknown with 128 GB")
    }

    @Test("network gate stays strict M5 Ultra; local_only is driven solely by catalog metadata")
    func networkGateAndCatalogDrivenLocalOnly() throws {
        let m4Max128 = hardware(.m4, .max, memoryGb: 128)
        let m4Max32 = hardware(.m4, .max, memoryGb: 32)
        for id in [
            MuseGlimmerModelPolicy.catalogModelID,
            MuseGlimmerModelPolicy.localModelID,
            MuseGlimmerModelPolicy.eigenLabsModelID,
        ] {
            // Network required capabilities match #2902 strictly: [apple_m5, mlx_nax, muse_glimmer_v1].
            #expect(ModelRuntimeRequirements.requiredCapabilities(for: id) == [.appleM5, .mlxNAX, .museGlimmer])
            // Without metadata.local_only, Muse Glimmer is NOT hard-coded local-only:
            #expect(!ModelRuntimeRequirements.isLocalOnly(modelID: id))
            // Non-M5-Ultra Macs are blocked from network serving by the #2902 gate:
            #expect(!ModelRuntimeRequirements.isNetworkEligible(
                modelID: id, available: [.appleM5, .mlxNAX, .modelRevisions]))
            // M5 Ultra with all three capabilities IS network-eligible if catalog promotes it (local_only absent/false):
            #expect(ModelRuntimeRequirements.isNetworkEligible(
                modelID: id, available: [.appleM5, .mlxNAX, .museGlimmer]))
            // When catalog marks metadata.local_only == true, even M5 Ultra is blocked from network serving:
            let localEntry = CatalogModel(
                id: id, s3Name: "muse", displayName: "Muse", sizeGb: 25,
                metadata: ["local_only": .bool(true)])
            #expect(ModelRuntimeRequirements.isLocalOnly(modelID: id, catalogEntry: localEntry))
            #expect(!ModelRuntimeRequirements.isNetworkEligible(
                modelID: id, catalogEntry: localEntry, available: [.appleM5, .mlxNAX, .museGlimmer]))
            #expect(!ModelRuntimeRequirements.isNetworkEligible(
                modelID: id, localOnlyModelIDs: [id], available: [.appleM5, .mlxNAX, .museGlimmer]))
            // Local eligibility uses MuseGlimmerLocalHardwareRequirement (>=48 GiB Apple Silicon)
            // without requiring muse_glimmer_v1 / apple_m5 / mlx_nax:
            #expect(ModelRuntimeRequirements.isLocalEligible(
                modelID: id, hardware: m4Max128, available: [.modelRevisions]))
            #expect(!ModelRuntimeRequirements.isLocalEligible(
                modelID: id, hardware: m4Max32, available: [.modelRevisions]))
            // Unknown future catalog capabilities still fail closed locally:
            #expect(!ModelRuntimeRequirements.isLocalEligible(
                modelID: id, catalogRequirements: [ProviderRuntimeCapability(rawValue: "future_cap_v9")],
                hardware: m4Max128, available: [.modelRevisions]))

            do {
                try ModelRuntimeRequirements.requireEligible(modelID: id, available: [.appleM5, .mlxNAX])
                Issue.record("expected the typed ineligibility")
            } catch let error as ModelRuntimeIneligibleError {
                #expect(error.eligibility.missing == [.museGlimmer])
                let message = try #require(error.errorDescription)
                #expect(message.contains(ModelRuntimeIneligibleError.permanentFailureMarker))
                #expect(message.hasSuffix("missing runtime capabilities [muse_glimmer_v1] (it requires an Apple M5 Ultra with at least 96 GB unified memory)"))
            }
        }

        // Display labels distinguish network M5 Ultra requirement vs local-only 48 GiB requirement.
        #expect(ProviderCapabilityLabels.label(for: .museGlimmer) == "Apple M5 Ultra with 96 GB")
        #expect(ModelRequirementLine.lines(modelID: Self.catalogID, catalogRequirements: nil, available: [.appleM5])
            == ["requires: Apple M5, NAX runtime, Apple M5 Ultra with 96 GB",
                "not eligible on this machine (missing: mlx_nax, muse_glimmer_v1)"])
        #expect(ModelRequirementLine.lines(
            modelID: Self.catalogID, catalogRequirements: [], available: [],
            isLocalOnly: true, hardware: m4Max128)
            == ["requires: Apple Silicon with 48 GB"])
        let tooSmallLines = ModelRequirementLine.lines(
            modelID: Self.catalogID, catalogRequirements: [], available: [],
            isLocalOnly: true, hardware: m4Max32)
        #expect(tooSmallLines.count == 2)
        #expect(tooSmallLines[0] == "requires: Apple Silicon with 48 GB")
        #expect(tooSmallLines[1].contains("not eligible on this machine"))
    }

    private static func model(_ id: String = catalogID) -> ModelInfo {
        ModelInfo(id: id, modelType: MuseGlimmerModelPolicy.modelType, sizeBytes: 1_000_000, estimatedMemoryGb: 1)
    }

    private static let config = ProviderConfig(
        provider: ProviderSettings(name: "muse-gate", memoryReserveGB: 1),
        backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 1),
        coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60))

    @Test("standalone serves Muse Glimmer on >=48 GiB M4 Max without muse_glimmer_v1; network loop blocks local_only and non-M5-Ultra")
    func advertisement() async throws {
        let m4Max128 = hardware(.m4, .max, memoryGb: 128)
        let m4Max32 = hardware(.m4, .max, memoryGb: 32)
        let m5Ultra512 = hardware(.m5, .ultra, memoryGb: 512)

        // StandaloneServer (--local) serves Muse Glimmer on M4 Max 128 GiB with NO muse_glimmer_v1 capability,
        // and refuses it on M4 Max 32 GiB.
        let standaloneM4 = StandaloneServer(
            config: StandaloneServerConfig(runtimeCapabilities: [.modelRevisions], hardware: m4Max128),
            models: [Self.model(), Self.model(MuseGlimmerModelPolicy.eigenLabsModelID)])
        #expect(Set(await standaloneM4.advertisedModelIds())
            == Set([Self.catalogID, MuseGlimmerModelPolicy.eigenLabsModelID]))

        let standaloneSmall = StandaloneServer(
            config: StandaloneServerConfig(runtimeCapabilities: [.modelRevisions], hardware: m4Max32),
            models: [Self.model()])
        #expect(await standaloneSmall.advertisedModelIds().isEmpty)

        // Network ProviderLoop & CoordinatorClientCodec exclude local_only Muse Glimmer even on M5 Ultra.
        let localOnlyIDs: Set<String> = [Self.catalogID]
        let m5Caps: Set<ProviderRuntimeCapability> = [.appleM5, .mlxNAX, .modelRevisions, .cachePolicy, .museGlimmer]
        let localOnlyLoop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0", hardware: m5Ultra512,
                models: [Self.model()], config: Self.config,
                runtimeCapabilities: m5Caps, autopilotInventory: [Self.model()],
                localOnlyModelIDs: localOnlyIDs),
            attestationSigner: nil)
        #expect(await localOnlyLoop.isModelAdvertised(Self.catalogID) == false)

        let coordLocalOnly = CoordinatorClientConfig(
            url: "ws://127.0.0.1:0", hardware: m5Ultra512,
            models: [Self.model()], backendName: "mlx-swift",
            runtimeCapabilities: m5Caps, autopilotInventory: [Self.model()],
            localOnlyModelIDs: localOnlyIDs)
        guard case .register(let registerLocal) = CoordinatorClientCodec.registrationMessage(from: coordLocalOnly) else {
            Issue.record("expected register message")
            return
        }
        #expect(registerLocal.models.isEmpty)
        #expect(registerLocal.autopilotInventory?.isEmpty ?? true)

        // Even when local_only is unset, M4 Max 128 GiB (no muse_glimmer_v1) still cannot advertise Muse Glimmer.
        let coordM4 = CoordinatorClientConfig(
            url: "ws://127.0.0.1:0", hardware: m4Max128,
            models: [Self.model()], backendName: "mlx-swift",
            runtimeCapabilities: [.modelRevisions, .cachePolicy])
        guard case .register(let registerM4) = CoordinatorClientCodec.registrationMessage(from: coordM4) else {
            Issue.record("expected register message")
            return
        }
        #expect(registerM4.models.isEmpty)
    }

    @Test("network loop refuses Muse Glimmer without M5 Ultra capabilities and refuses local_only before disk work")
    func loadRefusal() async throws {
        let config = Self.config
        let work = Reads()
        let loop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0", hardware: hardware(.m4, .max, memoryGb: 128),
                models: [Self.model()], config: config, runtimeCapabilities: [.modelRevisions]),
            attestationSigner: nil,
            beforeModelLoad: { _ in _ = work.read(nil) })
        do {
            try await loop.ensureModelLoaded(modelId: Self.catalogID)
            Issue.record("expected the typed ineligibility")
        } catch let error as ModelRuntimeIneligibleError {
            #expect(error.eligibility.missing == [.appleM5, .mlxNAX, .museGlimmer])
        }
        #expect(work.total == 0)

        // Even on M5 Ultra with all capabilities, a local_only catalog model is refused on the network loop.
        let qualifiedLoop = try ProviderLoop(
            config: ProviderLoopConfig(
                coordinatorURL: "ws://127.0.0.1:0", hardware: hardware(.m5, .ultra, memoryGb: 512),
                models: [Self.model()], config: config,
                runtimeCapabilities: [.appleM5, .mlxNAX, .modelRevisions, .museGlimmer],
                localOnlyModelIDs: [Self.catalogID]),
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

    @Test("ModelCatalogClient opts into include_local_only=1 by default and can omit it explicitly")
    func catalogClientIncludeLocalOnlyQueryParam() async throws {
        let host = "catalog-local-only-\(UUID().uuidString.lowercased()).test"
        LocalOnlyMockURLProtocol.register(host: host) { _ in
            (200, Data(#"{"models":[]}"#.utf8))
        }
        defer { LocalOnlyMockURLProtocol.unregister(host: host) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [LocalOnlyMockURLProtocol.self]
        let client = ModelCatalogClient(
            coordinatorURL: "https://\(host)",
            urlSession: URLSession(configuration: sessionConfig))

        _ = try await client.fetchCatalog(typeFilter: "text")
        _ = try await client.fetchCatalogSnapshot(typeFilter: nil, includeAliases: true, includeLocalOnly: false)

        let urls = LocalOnlyMockURLProtocol.requests(host: host)
        #expect(urls.count == 2)
        let firstQuery = URLComponents(url: urls[0], resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(firstQuery.contains(URLQueryItem(name: "include_local_only", value: "1")))
        let secondQuery = URLComponents(url: urls[1], resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(!secondQuery.contains { $0.name == "include_local_only" })
        #expect(secondQuery.contains(URLQueryItem(name: "include_aliases", value: "1")))
    }

    @Test("single download fetches both local_only target and metadata.spec_dec drafter and handles partial drafter failure cleanly")
    func singleDownloadIncludesSpecDecDrafterAndHandlesPartialFailure() async throws {
        let host = "single-dl-\(UUID().uuidString.lowercased()).test"
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("single-dl-\(UUID().uuidString)", isDirectory: true)
        let cacheRoot = tempRoot.appendingPathComponent("hf-cache", isDirectory: true)
        let specDecRoot = tempRoot.appendingPathComponent("spec-dec", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        defer {
            LocalOnlyMockURLProtocol.unregister(host: host)
            ModelScanner.configureCacheDirectory(nil)
            try? FileManager.default.removeItem(at: tempRoot)
        }
        ModelScanner.configureCacheDirectory(cacheRoot.path)

        let targetBytes = Data("target-weights-payload".utf8)
        let targetSHA = sha256Hex(targetBytes)
        let targetPrefix = "v2/muse-glimmer-30b/v1"
        let targetAgg = aggregateSHA256Hex([("config.json", targetBytes)])
        let targetManifestJSON = """
        {
          "schema_version": 1,
          "model_id": "muse-glimmer-30b",
          "version": "v1",
          "r2_prefix": "\(targetPrefix)",
          "aggregate_sha256": "\(targetAgg)",
          "total_size_bytes": \(targetBytes.count),
          "file_count": 1,
          "created_at": "2026-12-16T00:00:00Z",
          "files": [{"path":"config.json","size_bytes":\(targetBytes.count),"sha256":"\(targetSHA)","role":"config"}]
        }
        """

        let draftConfigBytes = Data(#"{"model_type":"muse_glimmer_dflash"}"#.utf8)
        let draftConfigSHA = sha256Hex(draftConfigBytes)
        let draftBytes = Data("drafter-weights-payload".utf8)
        let draftSHA = sha256Hex(draftBytes)
        let draftTotalBytes = draftConfigBytes.count + draftBytes.count
        let draftPrefix = "v2/muse-glimmer-30b-dflash/v1"
        let draftAgg = aggregateSHA256Hex([("config.json", draftConfigBytes), ("model.safetensors", draftBytes)])
        let draftManifestData = Data("""
        {
          "schema_version": 1,
          "model_id": "muse-glimmer-30b-dflash",
          "version": "v1",
          "r2_prefix": "\(draftPrefix)",
          "aggregate_sha256": "\(draftAgg)",
          "total_size_bytes": \(draftTotalBytes),
          "file_count": 2,
          "created_at": "2026-12-16T00:00:00Z",
          "files": [
            {"path":"config.json","size_bytes":\(draftConfigBytes.count),"sha256":"\(draftConfigSHA)","role":"config"},
            {"path":"model.safetensors","size_bytes":\(draftBytes.count),"sha256":"\(draftSHA)","role":"weight"}
          ]
        }
        """.utf8)
        let draftManifestSHA = sha256Hex(draftManifestData)

        let failDrafterLock = NSLock()
        nonisolated(unsafe) var failDrafter = false

        LocalOnlyMockURLProtocol.register(host: host) { req in
            let path = req.url?.path ?? ""
            if path == "/\(targetPrefix)/manifest.json" {
                return (200, Data(targetManifestJSON.utf8))
            }
            if path == "/\(targetPrefix)/config.json" {
                return (200, targetBytes)
            }
            if path.hasPrefix("/\(draftPrefix)/") {
                let shouldFail = failDrafterLock.withLock { failDrafter }
                if shouldFail { return (503, Data("drafter unavailable".utf8)) }
                if path == "/\(draftPrefix)/manifest.json" { return (200, draftManifestData) }
                if path == "/\(draftPrefix)/config.json" { return (200, draftConfigBytes) }
                if path == "/\(draftPrefix)/model.safetensors" { return (200, draftBytes) }
            }
            return (404, Data())
        }

        let model = CatalogModel(
            id: Self.catalogID,
            s3Name: "muse-glimmer-30b",
            displayName: "Muse Glimmer 30B",
            sizeGb: 25,
            minRamGb: 48,
            r2Prefix: targetPrefix,
            aggregateSHA256: targetAgg,
            metadata: [
                "local_only": .bool(true),
                "spec_dec": .object([
                    ("r2_prefix", .string(draftPrefix)),
                    ("manifest_sha256", .string(draftManifestSHA)),
                    ("config_sha256", .string(draftConfigSHA)),
                    ("total_size_bytes", .int(Int64(draftTotalBytes))),
                    ("file_count", .int(2)),
                    ("max_file_count", .int(4)),
                    ("allowed_file_types", .array([.string("config"), .string("weight")])),
                    ("revision", .string("v1")),
                ]),
            ])

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [LocalOnlyMockURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let m4Max128 = hardware(.m4, .max, memoryGb: 128)
        let downloader = ModelDownloader(
            r2CDNURL: "https://\(host)",
            urlSession: session,
            runtimeCapabilities: [.modelRevisions],
            hardware: m4Max128,
            specDecStoreRoot: specDecRoot)

        // 1. Partial failure (drafter 503): target downloads cleanly and spec-dec root has no corrupt publication.
        failDrafterLock.withLock { failDrafter = true }
        try await downloader.download(model: model)
        #expect(ModelScanner.resolveLocalPath(modelID: Self.catalogID) != nil)
        let draftDir = SpecDecStore.artifactDirectory(root: specDecRoot, r2Prefix: draftPrefix)
        #expect(!FileManager.default.fileExists(atPath: draftDir.path))

        // 2. Subsequent download (drafter healthy): reuses target and fetches + verifies drafter in one pass.
        failDrafterLock.withLock { failDrafter = false }
        try await downloader.download(model: model)
        #expect(FileManager.default.fileExists(atPath: draftDir.appendingPathComponent("model.safetensors").path))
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

        let extracted = LocalOnlyCatalogStore.localOnlyModelIDs(from: [catalogEntry, networkEntry])
        #expect(extracted == [genericID])

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-only-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        LocalOnlyCatalogStore.write(extracted, to: tempDir)
        #expect(LocalOnlyCatalogStore.read(from: tempDir) == [genericID])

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

        #expect(!AutopilotBuildEligibility.catalogAllows(
            catalogEntry, memoryGb: 64, runtimeCapabilities: [.modelRevisions]))
        let autopilotSettings = ModelAutopilotSettings(
            enabled: true, consentRecorded: true, selectedModels: [genericID], revision: "r1")
        let startOnline = AutopilotStartInventory(
            settings: autopilotSettings,
            catalog: [catalogEntry, networkEntry],
            recordedDownloads: [genericID: "sha256:generic-local-only"],
            memoryGb: 64,
            runtimeCapabilities: [.modelRevisions],
            localOnlyModelIDs: extracted)
        #expect(startOnline.inventory(from: [genericInfo]).isEmpty)

        let startOffline = AutopilotStartInventory(
            settings: autopilotSettings,
            catalog: nil,
            recordedDownloads: [genericID: "sha256:generic-local-only"],
            memoryGb: 64,
            runtimeCapabilities: [.modelRevisions],
            localOnlyModelIDs: extracted)
        #expect(startOffline.inventory(from: [genericInfo]).isEmpty)
    }
}
