// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderAppAttest
@testable import ProviderCore

/// The central LaunchAgent forwarding registry: every switch is classified
/// once, every reviewed value and off word reaches the installed plist exactly
/// as foreground mode sees it, and every forwarded switch is documented.
@Suite("LaunchAgent forwarding registry")
struct LaunchAgentForwardingRegistryTests {
    private static func plistEnvironment(
        programArguments: [String] = ["/test/darkbloom", "start", "--foreground"],
        environment: [String: String],
        label: String = LaunchAgent.label
    ) throws -> [String: String] {
        let plist = LaunchAgent.makeServicePlist(
            label: label, programArguments: programArguments,
            logPath: "/test/provider.log", environment: environment)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let decoded = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return decoded["EnvironmentVariables"] as? [String: String] ?? [:]
    }

    private static func watchdogPlistEnvironment(_ environment: [String: String]) throws -> [String: String] {
        let plist = WatchdogAgent.makeWatchdogPlist(
            label: "io.darkbloom.watchdog.test",
            programArguments: ["/test/darkbloom", "watchdog"],
            logPath: "/test/watchdog.log",
            environment: environment)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let decoded = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return decoded["EnvironmentVariables"] as? [String: String] ?? [:]
    }

    private static func provider(_ environment: [String: String]) -> [String: String] {
        LaunchAgent.passthroughEnvironment(
            from: environment, injected: [], qwen4ResidencyProjected: false)
    }

    @Test func registryClassifiesEverySwitchOnce() {
        let providerEntries = LaunchAgentForwardingRegistry.providerServiceEntries
        let providerKeys = providerEntries.map(\.key)
        #expect(Set(providerKeys).count == providerKeys.count)
        #expect(Set(LaunchAgent.passthroughEnvKeys).isSubset(of: Set(providerKeys)))
        #expect(Set(LaunchAgentForwardingRegistry.providerServiceKeys).isSubset(of: Set(providerKeys)))
        #expect(Set(LaunchAgent.inferencePassthroughEnvKeys).isSubset(of: Set(LaunchAgent.passthroughEnvKeys)))
        #expect(Set(LaunchAgentForwardingRegistry.providerInferenceKeys)
            .isSubset(of: Set(LaunchAgentForwardingRegistry.providerServiceKeys)))
        #expect(Set(LaunchAgentForwardingRegistry.watchdogEntries.map(\.key)).count
            == LaunchAgentForwardingRegistry.watchdogEntries.count)
        #expect(WatchdogAgent.passthroughEnvKeys == LaunchAgentForwardingRegistry.watchdogKeys)
        #expect(Set(providerKeys).intersection(LaunchAgentForwardingRegistry.watchdogKeys)
            == ["DARKBLOOM_KV_BACKEND_GUARD"])

        for key in Qwen4KillSwitches.all.map(\.key) {
            #expect(LaunchAgentForwardingRegistry.entry(for: key)?.rule == .restoringQwen4, "\(key)")
            #expect(!LaunchAgentForwardingRegistry.providerServiceKeys.contains(key), "\(key)")
        }
        for key in Gemma4KillSwitches.all.map(\.key) {
            let entry = LaunchAgentForwardingRegistry.entry(for: key)
            #expect(entry?.destination == .providerService, "\(key)")
            if key == "DARKBLOOM_GEMMA4_NAX_ROW_MAP" {
                #expect(entry?.rule == .verbatim, "\(key)")
            } else {
                #expect(entry?.rule == .exactValue, "\(key)")
            }
        }
        for key in ["DARKBLOOM_QWEN4_CHIP_TIERS", "DARKBLOOM_QWEN4_TIER_CONCURRENCY"] {
            #expect(LaunchAgentForwardingRegistry.entry(for: key)?.rule == .qwen4NetworkPolicy, "\(key)")
        }
        #expect(LaunchAgentForwardingRegistry.entry(for: EngineV2Factory.qwen4A3BStripeKey)?.rule
            == .exactValues(EngineV2Factory.reviewedPrefillStripes))
        #expect(LaunchAgentForwardingRegistry.entry(for: SystemMemory.availabilityEnvironmentKey)?.rule
            == .canonicalAvailability)
        #expect(LaunchAgentForwardingRegistry.entry(for: Qwen4NgramResidency.environmentKey)?.rule
            == .qwen4NgramResidency)
        #expect(LaunchAgentForwardingRegistry.entry(for: Qwen4NgramResidency.residencyEnvironmentKey)?.rule
            == .qwen4NgramResidency)
        #expect(LaunchAgentForwardingRegistry.entry(for: AppAttestWorkerSelection.qualificationEnvironment)?.rule
            == .exactValues(["1"]))
        #expect(LaunchAgentForwardingRegistry.entry(for: GemmaOptimizationEnvironment.safeR1Key)?.rule
            == .exactValues(["1"]))
        #expect(LaunchAgentForwardingRegistry.entry(for: MixedPrefillPolicy.modelKey)?.rule
            == .singleMacMixedPrefill)
        #expect(LaunchAgent.passthroughEnvKeys.contains("DARKBLOOM_KV_BACKEND_GUARD"))
        #expect(WatchdogAgent.passthroughEnvKeys.contains("DARKBLOOM_KV_BACKEND_GUARD"))
    }

    @Test func everyExactProviderSwitchForwardsExactValueAndOffWord() throws {
        let entries = LaunchAgentForwardingRegistry.providerServiceEntries.filter { $0.rule == .exactValue }
        #expect(!entries.isEmpty)
        let values = ["0", "off", "OFF", " false ", "no", "1", "true", "on", "yes", "custom", " 0 "]
        for entry in entries {
            for value in values {
                #expect(Self.provider([entry.key: value]) == [entry.key: value], "\(entry.key)=\(value)")
            }
            #expect(Self.provider([entry.key: ""])[entry.key] == nil, "\(entry.key)=empty")
            #expect(Self.provider([:])[entry.key] == nil, "\(entry.key)=absent")
        }

        var environment: [String: String] = [:]
        let cycle = ["0", "off", "1", "on", "custom", " false "]
        for (index, entry) in entries.enumerated() {
            environment[entry.key] = cycle[index % cycle.count]
        }
        #expect(Self.provider(environment) == environment)
        #expect(try Self.plistEnvironment(environment: environment) == environment)

        var empties: [String: String] = [:]
        for entry in entries { empties[entry.key] = "" }
        #expect(Self.provider(empties).isEmpty)
        #expect(try Self.plistEnvironment(environment: empties).isEmpty)
    }

    @Test func everyQwen4KillSwitchForwardsOnlyRestoringValues() throws {
        let entries = LaunchAgentForwardingRegistry.providerServiceEntries.filter { $0.rule == .restoringQwen4 }
        #expect(entries.count == Qwen4KillSwitches.all.count)
        for entry in entries {
            guard let kill = Qwen4KillSwitches.byKey[entry.key] else {
                Issue.record("missing Qwen4 kill switch entry for \(entry.key)")
                continue
            }
            for restoring in kill.restoringValues {
                #expect(Self.provider([kill.key: restoring]) == [kill.key: restoring],
                    "\(kill.key)=\(restoring)")
            }
            let opposite = kill.restoringValue == "1" ? "0" : "1"
            for rejected in [opposite, "", "2", "4096", "invalid"] where !kill.restoringValues.contains(rejected) {
                #expect(Self.provider([kill.key: rejected])[kill.key] == nil, "\(kill.key)=\(rejected)")
            }
            for word in ["off", " OFF ", "false", "no"] {
                let forwarded = Self.provider([kill.key: word])[kill.key]
                #expect(forwarded == (kill.restore == .offWord ? word : nil), "\(kill.key)=\(word)")
            }
            for word in ["on", " TRUE ", "yes"] {
                let forwarded = Self.provider([kill.key: word])[kill.key]
                #expect(forwarded == (kill.restore == .onWord ? word : nil), "\(kill.key)=\(word)")
            }
        }

        var environment: [String: String] = [:]
        for kill in Qwen4KillSwitches.all { environment[kill.key] = kill.restoringValue }
        #expect(Self.provider(environment) == environment)
        #expect(try Self.plistEnvironment(environment: environment) == environment)
    }

    @Test func qwen4NetworkPolicySwitchesForwardOnlyParserAcceptedValues() throws {
        let tiersKey = "DARKBLOOM_QWEN4_CHIP_TIERS"
        let concurrencyKey = "DARKBLOOM_QWEN4_TIER_CONCURRENCY"
        for raw in ["ultra", " ULTRA ", "\tultra\n"] {
            let parsed = Qwen4NetworkPolicy.tiers(raw)
            #expect(parsed.rejected == nil && parsed.tiers == .ultraOnly, "\(raw)")
            #expect(Self.provider([tiersKey: raw])[tiersKey] == "ultra", "\(raw)")
        }
        for raw in ["max", "off", "1", "ultra,max", ""] {
            let parsed = Qwen4NetworkPolicy.tiers(raw)
            #expect(parsed.rejected != nil || raw.isEmpty, "\(raw)")
            #expect(Self.provider([tiersKey: raw])[tiersKey] == nil, "\(raw)")
        }
        for raw in ["off", " OFF ", "1", "2", "3", " 4 "] {
            let parsed = Qwen4NetworkPolicy.ceiling(raw, base: 4)
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            #expect(parsed.rejected == nil, "\(raw)")
            #expect(Self.provider([concurrencyKey: raw])[concurrencyKey] == normalized, "\(raw)")
            #expect(Qwen4NetworkPolicy.ceiling(normalized, base: 4).ceiling == parsed.ceiling, "\(raw)")
        }
        for raw in ["0", "5", "6", "-1", "custom", "1.5", ""] {
            let parsed = Qwen4NetworkPolicy.ceiling(raw, base: 4)
            #expect(parsed.rejected != nil || raw.isEmpty, "\(raw)")
            #expect(Self.provider([concurrencyKey: raw])[concurrencyKey] == nil, "\(raw)")
        }
        let accepted = [tiersKey: " ULTRA ", concurrencyKey: " OFF "]
        let expected = [tiersKey: "ultra", concurrencyKey: "off"]
        #expect(Self.provider(accepted) == expected)
        #expect(try Self.plistEnvironment(environment: accepted) == expected)
    }

    @Test func reviewedStripeValuesForwardAndOffWordsDoNot() throws {
        let key = EngineV2Factory.qwen4A3BStripeKey
        for width in EngineV2Factory.reviewedPrefillStripes {
            #expect(Self.provider([key: width]) == [key: width], width)
            #expect(try Self.plistEnvironment(environment: [key: width]) == [key: width], width)
            #expect(EngineV2Factory.qwen4A3BStripeOverride(
                modelType: "qwen4_moe", environment: [key: width]) == width, width)
        }
        for invalid in ["off", "false", "true", "1", "512", "1024", "16384", " 2048 ", "02048", ""] {
            #expect(Self.provider([key: invalid])[key] == nil, invalid)
            #expect(try Self.plistEnvironment(environment: [key: invalid])[key] == nil, invalid)
            #expect(EngineV2Factory.qwen4A3BStripeOverride(
                modelType: "qwen4_moe", environment: [key: invalid]) == nil, invalid)
        }
    }

    @Test func verbatimRowMapPreservesEmptyAndEveryExplicitValue() throws {
        let key = "DARKBLOOM_GEMMA4_NAX_ROW_MAP"
        for value in ["", "0", "1", "off", "on", "custom"] {
            #expect(Self.provider([key: value]) == [key: value], value)
            #expect(try Self.plistEnvironment(environment: [key: value]) == [key: value], value)
        }
        #expect(Self.provider([:])[key] == nil)
    }

    @Test func memoryAvailabilityMatchesForegroundAndIsCanonicalInService() throws {
        let key = SystemMemory.availabilityEnvironmentKey
        for value in ["", "reclaimable", " FREE-ONLY ", "typo"] {
            let foreground = [key: value]
            let daemon = Self.provider(foreground)
            let expected = SystemMemory.AvailabilityPolicy.resolve(value)
            #expect(SystemMemory.AvailabilityPolicy.resolve(daemon[key])
                == SystemMemory.AvailabilityPolicy.resolve(foreground[key]), value)
            #expect(daemon[key] == expected.rawValue, value)
            #expect(try Self.plistEnvironment(environment: foreground)[key] == expected.rawValue, value)
        }
        #expect(Self.provider([:])[key] == nil)
    }

    @Test func qwen4NgramResidencyForwardsOperatorValueUnlessProjected() throws {
        let switchKey = Qwen4NgramResidency.environmentKey
        let residencyKey = Qwen4NgramResidency.residencyEnvironmentKey
        #expect(switchKey != residencyKey)
        for key in [switchKey, residencyKey] {
            for value in ["0", "1", "off", "on", "custom"] {
                #expect(Self.provider([key: value]) == [key: value], "\(key)=\(value)")
            }
        }
        let projected = LaunchAgent.passthroughEnvironment(
            from: [switchKey: "1", residencyKey: "ssd"], injected: [], qwen4ResidencyProjected: true)
        #expect(projected[switchKey] == nil)
        #expect(projected[residencyKey] == "ssd")
        let marker = Qwen4NgramResidency.injectedMarkerKey
        #expect(Self.provider([switchKey: "1", marker: "1"])[switchKey] == nil)
        #expect(Self.provider([switchKey: "1", marker: "0"])[switchKey] == "1")
    }

    @Test func workerQualificationAndGemmaDrainForwardOnlyExactOne() throws {
        let workerKey = AppAttestWorkerSelection.qualificationEnvironment
        for value in ["", "0", "false", "true", "yes", "on", " 1 "] {
            #expect(Self.provider([workerKey: value])[workerKey] == nil, value)
            #expect(try Self.plistEnvironment(environment: [workerKey: value]).isEmpty, value)
        }
        #expect(Self.provider([workerKey: "1"]) == [workerKey: "1"])
        #expect(try Self.plistEnvironment(environment: [workerKey: "1"]) == [workerKey: "1"])
        #expect(AppAttestWorkerSelection.enabled(in: Self.provider([workerKey: "1"])))

        let drainKey = GemmaOptimizationEnvironment.safeR1Key
        for value in ["", "0", "trust", "on", " TRUE ", "1 "] {
            #expect(Self.provider([drainKey: value])[drainKey] == nil, value)
            #expect(try Self.plistEnvironment(environment: [drainKey: value]).isEmpty, value)
        }
        #expect(Self.provider([drainKey: "1"]) == [drainKey: "1"])
        #expect(try Self.plistEnvironment(environment: [drainKey: "1"]) == [drainKey: "1"])
    }

    @Test func mixedPrefillModelEntryIsSingleMacServicePlistOnly() throws {
        let modelKey = MixedPrefillPolicy.modelKey
        let globalKey = MixedPrefillPolicy.globalKey
        let model = "gemma-4-26b-qat-4bit"
        let entry = "\(model)=1024"
        #expect(Self.provider([modelKey: entry])[modelKey] == nil)
        #expect(Self.provider([globalKey: entry])[globalKey] == nil)

        let service = try Self.plistEnvironment(environment: [modelKey: entry])
        #expect(service == [modelKey: entry])
        #expect(MixedPrefillPolicy.resolve(modelID: model, profile: nil, environment: [modelKey: entry]) == 1024)
        #expect(MixedPrefillPolicy.resolve(modelID: model, profile: nil, environment: service) == 1024)

        let cluster = try Self.plistEnvironment(
            programArguments: ["/test/darkbloom", "start", "--foreground", "--cluster-member"],
            environment: [modelKey: entry])
        #expect(cluster.isEmpty)
        let local = try Self.plistEnvironment(
            programArguments: LaunchAgent.localProgramArguments(
                binaryPath: "/test/darkbloom", models: [model], configPath: nil,
                port: 8080, bind: "127.0.0.1", noAuth: false),
            environment: [modelKey: entry])
        #expect(local == [modelKey: entry])
        for invalid in ["", "\(model)=0", "\(model)=512", "\(model)=01024", "other=1024"] {
            #expect(try Self.plistEnvironment(environment: [modelKey: invalid]).isEmpty, invalid)
        }
    }

    @Test func everyWatchdogSwitchForwardsExactValue() throws {
        for entry in LaunchAgentForwardingRegistry.watchdogEntries {
            #expect(entry.rule == .exactValue)
            #expect(WatchdogAgent.passthroughEnvKeys.contains(entry.key))
            for value in ["0", "1", "off", "true", "/tmp/state.json", " arbitrary "] {
                #expect(WatchdogAgent.passthroughEnvironment(from: [entry.key: value])
                    == [entry.key: value], "\(entry.key)=\(value)")
            }
            #expect(WatchdogAgent.passthroughEnvironment(from: [entry.key: ""])[entry.key] == nil)
        }
        var environment: [String: String] = [:]
        for entry in LaunchAgentForwardingRegistry.watchdogEntries {
            environment[entry.key] = entry.key == "DARKBLOOM_KV_BACKEND_GUARD" ? "/tmp/guard.json" : "1"
        }
        #expect(WatchdogAgent.passthroughEnvironment(from: environment) == environment)
        #expect(try Self.watchdogPlistEnvironment(environment) == environment)
        #expect(WatchdogAgent.passthroughEnvironment(from: ["UNRELATED_SECRET": "x"]).isEmpty)
        #expect(try Self.watchdogPlistEnvironment(["UNRELATED_SECRET": "x"]).isEmpty)
        let guardKey = "DARKBLOOM_KV_BACKEND_GUARD"
        #expect(Self.provider([guardKey: "/tmp/guard.json"]) == [guardKey: "/tmp/guard.json"])
    }

    @Test func everyForwardedSwitchIsDocumented() throws {
        var root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(
            atPath: root.appendingPathComponent("docs/reference/configuration.md").path) {
            let parent = root.deletingLastPathComponent()
            if parent.path == root.path { break }
            root = parent
        }
        let config = try String(
            contentsOf: root.appendingPathComponent("docs/reference/configuration.md"), encoding: .utf8)
        let cli = try String(
            contentsOf: root.appendingPathComponent("docs/provider/cli-reference.md"), encoding: .utf8)
        let docs = config + "\n" + cli
        let missing = LaunchAgentForwardingRegistry.entries.map(\.key).filter { !docs.contains($0) }
        #expect(missing.isEmpty, "undocumented forwarded switches: \(missing.sorted().joined(separator: ", "))")
    }
}
