import Foundation
import Testing

@testable import ProviderCore

/// The shared paged-MTP engine rollback switches read by the linked SDK
/// (`mlx-swift-lm` `PagedSegmentAttention.swift`) must reach an installed
/// service exactly as a foreground provider sees them, and the removed Gemma 4
/// certified-head switches must stay unforwarded and unclassified.
@Suite("Paged MTP engine rollback forwarding")
struct PagedMTPRollbackForwardingTests {
    static let keys = [
        "DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_PAGED_MTP_MULTI_QUERY",
    ]
    static let removedCertifiedHeadKeys = [
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK",
    ]
    static let values = ["0", "1", "off", "false", "on", "unexpected", " 0 "]

    static func plistEnvironment(_ environment: [String: String]) throws -> [String: String] {
        let plist = LaunchAgent.makeServicePlist(
            label: LaunchAgent.label,
            programArguments: [
                "/usr/local/bin/darkbloom", "start", "--foreground",
                "--model", "gemma-4-26b-qat-4bit",
            ],
            logPath: "/tmp/darkbloom-paged-mtp-test.log",
            environment: environment)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let decoded = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return decoded["EnvironmentVariables"] as? [String: String] ?? [:]
    }

    static func clusterEnvironment(_ environment: [String: String]) throws -> [String: String] {
        try ClusterServiceAgent.job(
            executablePath: "/usr/local/bin/darkbloom",
            serviceOptions: [],
            logPath: URL(fileURLWithPath: "/tmp/darkbloom-paged-mtp-cluster.log"),
            environment: environment
        ).environment
    }

    /// The pinned SDK parses both switches as `environment[key] != "0"`.
    static func sdkEnabled(_ environment: [String: String], key: String) -> Bool {
        environment[key] != "0"
    }

    @Test func providerPlistForwardsExactValuesAndDropsEmpty() throws {
        for key in Self.keys {
            for value in Self.values {
                let environment = try Self.plistEnvironment([key: value])
                #expect(environment[key] == value, "\(key)=\(value)")
                #expect(environment == [key: value], "\(key)=\(value)")
            }
            #expect(try Self.plistEnvironment([key: ""])[key] == nil, "\(key)=empty")
            #expect(try Self.plistEnvironment([:])[key] == nil, "\(key)=absent")
        }
        var all: [String: String] = [:]
        for (index, key) in Self.keys.enumerated() {
            all[key] = Self.values[index % Self.values.count]
        }
        #expect(try Self.plistEnvironment(all) == all)
    }

    @Test func clusterServiceForwardsExactValuesAndDropsEmpty() throws {
        for key in Self.keys {
            for value in Self.values {
                let environment = try Self.clusterEnvironment([key: value])
                #expect(environment[key] == value, "\(key)=\(value)")
                #expect(environment == [key: value], "\(key)=\(value)")
            }
            #expect(try Self.clusterEnvironment([key: ""])[key] == nil, "\(key)=empty")
            #expect(try Self.clusterEnvironment([:])[key] == nil, "\(key)=absent")
        }
        var all: [String: String] = [:]
        for (index, key) in Self.keys.enumerated() {
            all[key] = Self.values[index % Self.values.count]
        }
        #expect(try Self.clusterEnvironment(all) == all)
    }

    @Test func installedAndForegroundAgreeOnEveryOperatorValue() throws {
        for key in Self.keys {
            for value in Self.values + [""] {
                let foreground = [key: value]
                let providerPlist = try Self.plistEnvironment(foreground)
                let clusterPlist = try Self.clusterEnvironment(foreground)
                #expect(
                    Self.sdkEnabled(foreground, key: key)
                        == Self.sdkEnabled(providerPlist, key: key),
                    "\(key)=\(value) provider")
                #expect(
                    Self.sdkEnabled(foreground, key: key)
                        == Self.sdkEnabled(clusterPlist, key: key),
                    "\(key)=\(value) cluster")
            }
            #expect(Self.sdkEnabled([:], key: key))
            #expect(!Self.sdkEnabled([key: "0"], key: key))
        }
    }

    @Test func removedCertifiedHeadSwitchesStayUnforwardedAndUnclassified() throws {
        for key in Self.removedCertifiedHeadKeys {
            #expect(!EngineRollbackForwarding.keys.contains(key), "\(key)")
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(!LaunchAgent.passthroughEnvKeys.contains(key), "\(key)")
            #expect(!Gemma4KillSwitches.all.contains { $0.key == key }, "\(key)")
            #expect(try Self.plistEnvironment([key: "1"])[key] == nil, "\(key) plist")
            #expect(try Self.clusterEnvironment([key: "1"])[key] == nil, "\(key) cluster")
        }
    }

    @Test func everyGemma4KillSwitchReachesTheInstalledPlist() throws {
        for entry in Gemma4KillSwitches.all {
            let environment = try Self.plistEnvironment([entry.key: "0"])
            #expect(environment[entry.key] == "0", "\(entry.key)")
        }
    }

    @Test func documentedReferenceNamesBothSwitchesAndHelper() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Config
            .deletingLastPathComponent()  // ProviderCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // provider-swift
            .deletingLastPathComponent()  // repository root
        let reference = try String(
            contentsOf: repository.appendingPathComponent("docs/reference/configuration.md"),
            encoding: .utf8)
        #expect(reference.contains("EngineRollbackForwarding"))
        for key in Self.keys {
            #expect(reference.contains(entryRow(for: key, in: reference)), "\(key)")
        }
    }

    private func entryRow(for key: String, in reference: String) -> String {
        "| `\(key)` | exact `0` disables"
    }
}
