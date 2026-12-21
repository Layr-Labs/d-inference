// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLLM
import Testing

@testable import ProviderCore

/// The n-gram table residency of native Qwen4 models: the SDK's process
/// switch `DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD` (forwarded by the LaunchAgent),
/// and `[backend] qwen4_ngram_residency_by_model`, projected into it.
@Suite("Qwen4 n-gram residency setting")
struct Qwen4NgramResidencyTests {
    static let key = Qwen4NgramResidency.environmentKey
    static let a3b = Qwen4ModelIdentity.qwen4MoERegistryModelID
    static let flashNext = Qwen4ModelIdentity.registryModelID

    @Test func networkPolicyPinsMemoryAndDropsBothOffloadSwitches() {
        let named = Qwen4NgramResidency.residencyEnvironmentKey
        let environment = [Self.key: "on", named: "mmap", Qwen4NgramResidency.injectedMarkerKey: "1"]
        let projection = Qwen4NgramResidency.projection(
            byModel: [Self.a3b: "ssd", Self.flashNext: "memory"], environment: environment, allowSSDOffload: false)
        #expect(projection.value == "0")
        #expect(!projection.operatorOverride && projection.conflict == nil)
        #expect(projection.ignored == ["\(Self.a3b): SSD offload is disabled"])

        let forwarded = LaunchAgent.passthroughEnvironment(
            from: environment, qwen4ResidencyProjected: false, allowQwen4SSDOffload: false)
        #expect(forwarded[Self.key] == nil && forwarded[named] == nil)
        #expect(forwarded[Qwen4NgramResidency.injectedMarkerKey] == nil)
    }

    @Test func enforcedResidencyReplacesBothProcessOverrides() async {
        await #expect(processExitsWith: .success) {
            let named = Qwen4NgramResidency.residencyEnvironmentKey
            let offload = Qwen4NgramResidency.environmentKey
            let marker = Qwen4NgramResidency.injectedMarkerKey
            setenv(named, "ssd", 1)
            setenv(offload, "1", 1)
            Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing(enforced: false)
            #expect(getenv(named).map { String(cString: $0) } == "ssd")
            let projected = Qwen4NgramResidency.apply(byModel: [:], allowSSDOffload: false)
            #expect(projected.value == "0")
            #expect(getenv(named).map { String(cString: $0) } == "memory")
            #expect(getenv(offload).map { String(cString: $0) } == "0")
            #expect(getenv(marker).map { String(cString: $0) } == "0")
            #expect(Qwen4ExpPLEResidency.resolvedMode(forModelType: "qwen4_exp") == .memory)
            exit(EXIT_SUCCESS)
        }
    }

    /// A release network start (`Start.run`, `Start.runForeground`) pins memory
    /// residency over whatever the operator set: the SDK then resolves memory
    /// for every Qwen4 type, the serving scrub keeps the pinned values as this
    /// process's own, and the LaunchAgent forwards none of them. A debug build's
    /// start leaves the operator's values as they are.
    @Test func aReleaseNetworkStartPinsMemoryResidency() async {
        await #expect(processExitsWith: .success) {
            let named = Qwen4NgramResidency.residencyEnvironmentKey
            let offload = Qwen4NgramResidency.environmentKey
            let marker = Qwen4NgramResidency.injectedMarkerKey
            func read(_ key: String) -> String? { getenv(key).map { String(cString: $0) } }
            setenv(named, "ssd", 1)
            setenv(offload, "1", 1)
            Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing(enforced: false)
            #expect(read(named) == "ssd" && read(offload) == "1" && read(marker) == nil)
            #expect(!Qwen4NgramResidency.projectedHere)

            Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing(enforced: true)
            #expect(read(named) == "memory" && read(offload) == "0" && read(marker) == "0")
            #expect(Qwen4NgramResidency.projectedHere)
            for modelType in ["qwen4_moe", "qwen4_moe_text", "qwen4_exp", "qwen4_exp_text"] {
                #expect(Qwen4ExpPLEResidency.resolvedMode(forModelType: modelType) == .memory, "\(modelType)")
            }
            var pinned: [String: String] = [:]
            for key in [named, offload, marker] { pinned[key] = read(key) }
            #expect(ServingProcessEnvironment.disallowedKeys(
                in: pinned, injected: [], allowQwen4SSDOffload: false).isEmpty)
            #expect(LaunchAgent.passthroughEnvironment(from: pinned, injected: [], allowQwen4SSDOffload: false).isEmpty)
            exit(EXIT_SUCCESS)
        }
    }

    /// Flash-Next on a release network start: the pinned residency replaces an
    /// operator's SSD settings, so the SDK loads its n-gram table in memory and
    /// the scanner quotes it that way (no SSD-offloaded bytes, no native SSD
    /// supplement, the ordinary padded estimate). The network offers that
    /// quote where it fits; the same snapshot quoted for SSD is never offered
    /// where memory is pinned.
    @Test func aReleaseNetworkStartQuotesAndOffersFlashNextWithItsTableInMemory() async {
        await #expect(processExitsWith: .success) {
            let snapshot = try Qwen4NgramResidencyTests.flashNextSnapshot()
            let id = Qwen4ModelIdentity.registryModelID
            setenv(Qwen4NgramResidency.residencyEnvironmentKey, "ssd", 1)
            setenv(Qwen4NgramResidency.environmentKey, "1", 1)
            let ssd = try #require(ModelScanner.parseModelInfo(snapshotDir: snapshot, modelName: id))
            #expect(ssd.ssdOffloadedWeightBytes == 64)
            #expect(Qwen4NetworkPolicy.flashNextWithheldReason(ssd, pinsMemoryResidency: true, memoryGb: 512) != nil)
            #expect(Qwen4NetworkPolicy.flashNextWithheldReason(ssd, pinsMemoryResidency: false, memoryGb: 512) == nil)

            Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing(enforced: true)
            #expect(Qwen4ExpPLEResidency.resolvedMode(forModelType: "qwen4_exp") == .memory)
            #expect(Qwen4ExpPLEResidency.resolvedMode(forModelType: "qwen4_exp_text") == .memory)
            let memory = try #require(ModelScanner.parseModelInfo(snapshotDir: snapshot, modelName: id))
            #expect(memory.ssdOffloadedWeightBytes == nil && memory.nativeLoadTransientBytes == nil)
            #expect(memory.sizeBytes == ssd.sizeBytes)
            #expect(abs(memory.estimatedMemoryGb - Double(memory.sizeBytes) / 1_073_741_824 * 1.2) < 1e-12)
            #expect(Qwen4NetworkPolicy.flashNextWithheldReason(memory, pinsMemoryResidency: true, memoryGb: 256) != nil)
            #expect(Qwen4NetworkPolicy.flashNextWithheldReason(memory, pinsMemoryResidency: true, memoryGb: 256, offersResident: true) == nil)
            #expect(Qwen4NgramResidency.reportLoaded(.memory, modelType: "qwen4_exp", modelID: id))
            #expect(!Qwen4NgramResidency.reportLoaded(.ssd, modelType: "qwen4_exp", modelID: id))
            try? FileManager.default.removeItem(at: snapshot)
            exit(EXIT_SUCCESS)
        }
    }

    /// A `qwen4_exp` snapshot whose two n-gram table shards (64 bytes) the SDK
    /// keeps on SSD when offload is on, beside one compute tensor.
    static func flashNextSnapshot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("flash-next-residency-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let shardFile = "model.safetensors"
        let compute = "model.layers.0.compute.weight"
        var tensors: [String: Any] = [compute: ["dtype": "F32", "shape": [4, 2], "data_offsets": [64, 96]]]
        var weightMap = [compute: shardFile]
        for shard in 0..<2 {
            let key = "model.language_model.layers.1.ple.ngram_embedding.shards.\(shard).weight"
            tensors[key] = ["dtype": "U32", "shape": [4, 2], "data_offsets": [32 * shard, 32 * shard + 32]]
            weightMap[key] = shardFile
        }
        let header = try JSONSerialization.data(withJSONObject: tensors)
        var length = UInt64(header.count).littleEndian
        var file = withUnsafeBytes(of: &length) { Data($0) }
        file.append(header)
        file.append(Data(repeating: 0, count: 96))
        try file.write(to: root.appendingPathComponent(shardFile))
        try JSONSerialization.data(withJSONObject: ["weight_map": weightMap])
            .write(to: root.appendingPathComponent(Qwen4ExpMmapFootprint.indexFileName))
        try Data(#"{"model_type": "qwen4_exp"}"#.utf8).write(to: root.appendingPathComponent("config.json"))
        return root
    }

    /// Both residency keys reach an installed service only from a build that
    /// allows SSD offload; a release build's registry drops them, a projected
    /// switch included, whatever the value.
    @Test func aReleaseBuildForwardsNeitherResidencyKey() {
        let named = Qwen4NgramResidency.residencyEnvironmentKey
        for value in ["0", "1", "memory", "ssd", "mmap", "resident"] {
            for key in [Self.key, named] {
                let environment = [key: value]
                #expect(LaunchAgentForwardingRegistry.providerEnvironment(
                    from: environment, injected: [], qwen4ResidencyProjected: false,
                    allowQwen4SSDOffload: false).isEmpty, "\(key)=\(value)")
                #expect(LaunchAgentForwardingRegistry.providerEnvironment(
                    from: environment, injected: [], qwen4ResidencyProjected: false,
                    allowQwen4SSDOffload: true) == environment, "\(key)=\(value)")
            }
        }
        // This build's default, through the LaunchAgent's own entry point.
        let both = [Self.key: "1", named: "ssd"]
        #expect(LaunchAgent.passthroughEnvironment(from: both, injected: [], qwen4ResidencyProjected: false)
            == (ServiceLaunchCheck.enforcedInThisBuild ? [:] : both))
    }

    /// The Qwen4-35B-A3B shipping profile is unaffected by the pinned
    /// residency: memory is that model's default (its quote does not change),
    /// the profile sets neither residency key and still applies on its M5
    /// Ultra, and in a release build the serving scrub keeps the profile's and
    /// the residency's values while the service plist carries neither.
    @Test func thePinnedResidencyLeavesTheA3BShippingProfileInPlace() throws {
        let named = Qwen4NgramResidency.residencyEnvironmentKey
        let pinned = [named: Qwen4NgramResidency.memory.rawValue, Self.key: "0",
                      Qwen4NgramResidency.injectedMarkerKey: "0"]
        #expect(Qwen4NgramResidency.defaultResidency(for: .qwen4MoE35BA3B) == .memory)
        let args = ["darkbloom", "start", "--foreground", "--model", Self.a3b]
        let profile = try #require(SDKFeatureDefaults.shippingProfile(
            arguments: args, environment: pinned, device: { ("Apple M5 Ultra", "applegpu_g17d") }))
        #expect(profile.settings == SDKFeatureDefaults.shippingProfiles["applegpu_g17d"])
        #expect(profile.settings[named] == nil && profile.settings[Self.key] == nil)
        let plan = SDKFeatureDefaults.plan(onByDefault: [], shippingProfile: profile.settings, environment: pinned)
        #expect(plan.operatorShippingKeys.isEmpty)
        #expect(plan.set[named] == nil && plan.set[Self.key] == nil)
        let process = pinned.merging(plan.set) { _, applied in applied }
        #expect(ServingProcessEnvironment.disallowedKeys(
            in: process, injected: Set(plan.injected), qwen4ResidencyProjected: true,
            allowQwen4SSDOffload: false, removesRequestData: true).isEmpty)
        #expect(LaunchAgent.passthroughEnvironment(
            from: process, injected: Set(plan.injected), qwen4ResidencyProjected: true,
            allowQwen4SSDOffload: false).isEmpty)
    }

    @Test func operatorSwitchIsForwardedByTheLaunchAgent() {
        #expect(Self.key == "DARKBLOOM_QWEN4_PLE_SSD_OFFLOAD")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["1", "0", "on", "off"] {
            #expect(LaunchAgent.passthroughEnvironment(
                from: [Self.key: value], qwen4ResidencyProjected: false)[Self.key] == value)
        }
        #expect(LaunchAgent.passthroughEnvironment(from: [:], qwen4ResidencyProjected: false)[Self.key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(
            from: [Self.key: ""], qwen4ResidencyProjected: false)[Self.key] == nil)
    }

    @Test func aProjectedValueIsNeverPersistedIntoTheService() {
        // This process projected it.
        #expect(LaunchAgent.passthroughEnvironment(
            from: [Self.key: "1"], qwen4ResidencyProjected: true)[Self.key] == nil)
        // A parent `darkbloom` projected it (the marker holds the same value).
        let inherited = [Self.key: "1", Qwen4NgramResidency.injectedMarkerKey: "1"]
        #expect(LaunchAgent.passthroughEnvironment(from: inherited, qwen4ResidencyProjected: false)[Self.key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: inherited, qwen4ResidencyProjected: false)[
            Qwen4NgramResidency.injectedMarkerKey] == nil)
        // The operator changed it since: the marker no longer matches.
        let changed = [Self.key: "0", Qwen4NgramResidency.injectedMarkerKey: "1"]
        #expect(LaunchAgent.passthroughEnvironment(from: changed, qwen4ResidencyProjected: false)[Self.key] == "0")
    }

    @Test func eachBuildKeepsItsDefault() {
        #expect(Qwen4NgramResidency.defaultResidency(for: .qwen4MoE35BA3B) == .memory)
        #expect(Qwen4NgramResidency.defaultResidency(for: .flashNext) == .ssd)
        #expect(Qwen4ExpPLEResidency.residentByDefaultModelTypes == ["qwen4_moe", "qwen4_moe_text"])
        let none = Qwen4NgramResidency.projection(byModel: [:], environment: [:], projectedHere: false)
        #expect(none == .init())
        // Asking for a build's default changes nothing.
        let defaults = Qwen4NgramResidency.projection(
            byModel: [Self.a3b: "memory", Self.flashNext: "SSD "], environment: [:], projectedHere: false)
        #expect(defaults.value == nil && defaults.ignored.isEmpty && defaults.conflict == nil)
    }

    @Test func oneSwitchValueHonoursTheMap() {
        // A3B on SSD: Flash-Next's default is SSD too, so `1` gives both.
        for id in [Self.a3b, Qwen4ModelIdentity.qwen4MoEArtifactModelID, Qwen4ModelIdentity.qwen4MoEUpstreamModelID] {
            let ssd = Qwen4NgramResidency.projection(byModel: [id: "ssd"], environment: [:], projectedHere: false)
            #expect(ssd.value == "1", "\(id)")
        }
        // Flash-Next in memory: A3B's default is memory, so `0` gives both.
        let memory = Qwen4NgramResidency.projection(
            byModel: [Self.flashNext: "memory"], environment: [:], projectedHere: false)
        #expect(memory.value == "0")
        #expect(Qwen4NgramResidency.switchValue(memory.value) == .memory)
        #expect(Qwen4NgramResidency.switchValue("1") == .ssd)
    }

    @Test func aMapNoSingleValueCanHonourIsReportedAndLeavesTheDefaults() {
        let both = Qwen4NgramResidency.projection(
            byModel: [Self.a3b: "ssd", Self.flashNext: "memory"], environment: [:], projectedHere: false)
        #expect(both.value == nil)
        #expect(both.conflict != nil)
        let aliases = Qwen4NgramResidency.projection(
            byModel: [Self.a3b: "ssd", Qwen4ModelIdentity.qwen4MoEArtifactModelID: "memory"],
            environment: [:], projectedHere: false)
        #expect(aliases.value == nil && aliases.conflict != nil)
    }

    @Test func unknownModelsAndValuesAreIgnored() {
        let projection = Qwen4NgramResidency.projection(
            byModel: ["Qwen/Qwen4-35B-A3B": "ssd", "gemma-4-26b": "ssd", Self.a3b: "disk"],
            environment: [:], projectedHere: false)
        #expect(projection.value == nil)
        #expect(projection.ignored.count == 3)
        #expect(Qwen4NgramResidency.parse(" Memory\n") == .memory)
        #expect(Qwen4NgramResidency.parse("mmap") == nil)
    }

    @Test func theOperatorsSwitchWins() {
        for value in ["0", "1", "yes", "garbage"] {
            let projection = Qwen4NgramResidency.projection(
                byModel: [Self.a3b: "ssd"], environment: [Self.key: value], projectedHere: false)
            #expect(projection.operatorOverride, "\(value)")
            #expect(projection.value == nil, "\(value)")
        }
        // A value a parent projected is recomputed from this configuration.
        let inherited = [Self.key: "1", Qwen4NgramResidency.injectedMarkerKey: "1"]
        #expect(Qwen4NgramResidency.projection(
            byModel: [Self.flashNext: "memory"], environment: inherited, projectedHere: false).value == "0")
        #expect(Qwen4NgramResidency.projection(
            byModel: [Self.a3b: "ssd"], environment: [Self.key: "1"], projectedHere: true).value == "1")
        #expect(!Qwen4NgramResidency.projection(
            byModel: [:], environment: inherited, projectedHere: false).operatorOverride)
    }

    @Test func theSDKsNamedSwitchIsAnOperatorOverrideAndIsForwarded() {
        let named = Qwen4NgramResidency.residencyEnvironmentKey
        #expect(named == "DARKBLOOM_QWEN4_PLE_RESIDENCY")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(named))
        #expect(LaunchAgent.passthroughEnvironment(from: [named: "ssd"], qwen4ResidencyProjected: true)[named] == "ssd")
        for value in ["memory", "ssd", "garbage"] {
            let projection = Qwen4NgramResidency.projection(
                byModel: [Self.a3b: "ssd"], environment: [named: value], projectedHere: false)
            #expect(projection.operatorOverride && projection.value == nil, "\(value)")
        }
        // Blank is unset.
        #expect(Qwen4NgramResidency.projection(
            byModel: [Self.a3b: "ssd"], environment: [named: " "], projectedHere: false).value == "1")
        // The SDK resolves the named switch before the legacy one and the type defaults.
        #expect(Qwen4ExpPLEResidency.resolveMode(
            modelType: "qwen4_moe", requested: nil, environment: [named: "ssd", Self.key: "0"]) == .ssd)
        #expect(Qwen4ExpPLEResidency.resolveMode(modelType: "qwen4_moe", requested: nil, environment: [:]) == .memory)
        #expect(Qwen4ExpPLEResidency.resolveMode(modelType: "qwen4_exp", requested: nil, environment: [:]) == .ssd)
    }

    @Test func aLoadedModelsResidencyIsComparedWithTheQuote() {
        let quoted = Qwen4ExpPLEResidency.resolvedMode(forModelType: "qwen4_moe")
        #expect(Qwen4NgramResidency.reportLoaded(quoted, modelType: "qwen4_moe", modelID: Self.a3b))
        let other: Qwen4ExpPLEResidencyMode = quoted == .memory ? .ssd : .memory
        #expect(!Qwen4NgramResidency.reportLoaded(other, modelType: "qwen4_moe", modelID: Self.a3b))
    }

    @Test func configKeyDecodesAndIsWrittenOnlyWhenSet() throws {
        let config = ConfigManager.parse(
            """
            [provider]
            name = "test-provider"

            [backend.qwen4_ngram_residency_by_model]
            "qwen4-35b-a3b" = "ssd"
            """)
        #expect(config.backend.qwen4NgramResidencyByModel == ["qwen4-35b-a3b": "ssd"])
        let decoded = try JSONDecoder().decode(
            BackendSettings.self, from: JSONEncoder().encode(config.backend))
        #expect(decoded.qwen4NgramResidencyByModel == ["qwen4-35b-a3b": "ssd"])
        let empty = try JSONSerialization.jsonObject(with: JSONEncoder().encode(BackendSettings())) as? [String: Any]
        #expect(empty?["qwen4_ngram_residency_by_model"] == nil)
    }
}
