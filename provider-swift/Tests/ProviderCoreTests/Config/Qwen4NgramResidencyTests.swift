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
