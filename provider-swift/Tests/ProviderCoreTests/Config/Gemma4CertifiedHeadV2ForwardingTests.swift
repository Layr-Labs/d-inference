// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// O1-LM's Gemma 4 certified-head v2 sub-switches (SDK-read, once per
/// process, inside the default-off `DARKBLOOM_GEMMA4_CERTIFIED_HEAD` gate):
/// the LaunchAgent forwards the operator's value at its value through the
/// default injected set and the service plist, the provider invents no
/// default, the switches keep reviewed serving profiles at off words, and the
/// test-only `_FORCE_FALLBACK` key never reaches the service.
@Suite("SDK Gemma 4 certified-head v2 forwarding")
struct Gemma4CertifiedHeadV2ForwardingTests {
    static let keys = [
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE",
    ]
    static let parentKey = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD"
    static let testOnlyKey = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK"
    static let forwardedKeys = [parentKey] + keys
    static let reviewedValues = ["1", "true", "yes", "on", "0", "false", "no", "off"]

    static func serviceEnvironment(_ environment: [String: String]) -> [String: String]? {
        let plist = LaunchAgent.makeServicePlist(
            label: LaunchAgent.label,
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/darkbloom-certhead-v2-test.log",
            environment: environment)
        return plist["EnvironmentVariables"] as? [String: String]
    }

    static func truthy(_ raw: String?) -> Bool {
        guard let raw else { return false }
        return ["1", "true", "yes", "on"].contains(
            raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    @Test func subSwitchesAreClassifiedAsDefaultOffKillSwitches() throws {
        for key in Self.keys {
            let entry = try #require(Gemma4KillSwitches.byKey[key], "\(key)")
            #expect(entry.key == key, "\(key)")
            #expect(entry.restore == .offWord, "\(key)")
            #expect(entry.changesCapacity == false, "\(key)")
            #expect(entry.onByDefault == false, "\(key)")
            #expect(entry.restoringValue == "0", "\(key)")
            #expect(entry.restoringValues == ["0"], "\(key)")
            for value in ["0", "false", "no", "off", " OFF ", " False ", "No ", "0 "] {
                #expect(entry.restores(value), "\(key)=\(value)")
                #expect(
                    ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: value]),
                    "\(key)=\(value)")
            }
            for value in ["1", "on", "TRUE", "yes", "2"] {
                #expect(!entry.restores(value), "\(key)=\(value)")
                #expect(
                    !ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: value]),
                    "\(key)=\(value)")
            }
        }
    }

    @Test func unknownAndTestOnlyKeysDropReviewedProfiles() {
        let futureKey = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FUTURE"
        #expect(Gemma4KillSwitches.byKey[futureKey] == nil)
        for value in ["0", "1"] {
            #expect(
                !ServingPerformanceProfiles.runtimeOverridesAreAbsent([futureKey: value]),
                "\(futureKey)=\(value)")
        }
        #expect(Gemma4KillSwitches.byKey[Self.testOnlyKey] == nil)
        #expect(!Gemma4KillSwitches.all.map(\.key).contains(Self.testOnlyKey))
        for value in ["1", "0", "off"] {
            #expect(
                !ServingPerformanceProfiles.runtimeOverridesAreAbsent([Self.testOnlyKey: value]),
                "\(Self.testOnlyKey)=\(value)")
        }
    }

    @Test func operatorValueIsForwardedVerbatim() {
        for key in Self.keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in Self.reviewedValues {
                let forwarded = LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])
                #expect(forwarded[key] == value, "\(key)=\(value)")
            }
            #expect(LaunchAgent.passthroughEnvironment(from: [:], injected: [])[key] == nil, "\(key) unset")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: ""], injected: [])[key] == nil, "\(key) empty")
        }
    }

    @Test func installedServicePlistCarriesReviewedValues() {
        for key in Self.keys {
            for value in Self.reviewedValues {
                let environment = Self.serviceEnvironment([key: value])
                #expect(environment?[key] == value, "\(key)=\(value)")
            }
            // Empty is dropped like passthroughEnvironment, so the installed
            // service sees unset exactly as a foreground process reads it.
            #expect(Self.serviceEnvironment([:]) == nil, "\(key) unset")
            #expect(Self.serviceEnvironment([key: ""]) == nil, "\(key) empty")
        }
    }

    @Test func foregroundAndInstalledServiceAgree() throws {
        let values: [String?] = [nil, "", "0", "1", "off", "on", "true", "false", "yes", "no"]
        var checked = 0
        for parent in values {
            for multiRow in values {
                for temperature in values {
                    var source: [String: String] = [Self.testOnlyKey: "1"]
                    if let parent { source[Self.parentKey] = parent }
                    if let multiRow { source[Self.keys[0]] = multiRow }
                    if let temperature { source[Self.keys[1]] = temperature }

                    let effectiveForeground = Dictionary(
                        uniqueKeysWithValues: Self.forwardedKeys.compactMap { key -> (String, String)? in
                            guard let value = source[key], !value.isEmpty else { return nil }
                            return (key, value)
                        })
                    let forwarded = LaunchAgent.passthroughEnvironment(from: source, injected: [])
                    let installed = Self.serviceEnvironment(forwarded) ?? [:]
                    // The installed plist built straight from the source sees
                    // the same environment as the forwarded one.
                    let directlyInstalled = Self.serviceEnvironment(source) ?? [:]

                    #expect(installed[Self.testOnlyKey] == nil, "\(source)")
                    #expect(directlyInstalled[Self.testOnlyKey] == nil, "\(source)")
                    #expect(installed == directlyInstalled, "\(source)")
                    for key in Self.forwardedKeys {
                        #expect(installed[key] == effectiveForeground[key], "\(key) \(source)")
                        #expect(installed[key] == forwarded[key], "\(key) \(source)")
                        #expect(
                            (installed[key] != nil) == (effectiveForeground[key] != nil),
                            "\(key) presence \(source)")
                        // The SDK's process-once truthy parse sees the same
                        // on/off decision either way.
                        #expect(
                            Self.truthy(installed[key]) == Self.truthy(source[key]),
                            "\(key) truthy \(source)")
                    }
                    #expect(
                        Set(installed.keys.filter(Self.forwardedKeys.contains))
                            == Set(effectiveForeground.keys),
                        "\(source)")
                    checked += 1
                }
            }
        }
        #expect(checked == values.count * values.count * values.count)
    }

    @Test func theProviderSetsNoDefault() {
        let defaults = SDKFeatureDefaults.plan(environment: [:])
        let m5Ultra = SDKFeatureDefaults.plan(
            onByDefault: SDKFeatureDefaults.m5UltraOnly, environment: [:])
        for key in Self.keys {
            #expect(defaults.set[key] == nil, "\(key)")
            #expect(m5Ultra.set[key] == nil, "\(key)")
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(!SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            #expect(!SDKFeatureDefaults.m5UltraOnly.contains(key), "\(key)")
            let filtered = LaunchAgent.passthroughEnvironment(
                from: [key: "1"], injected: [key])
            #expect(filtered[key] == nil, "\(key) injected")
        }
    }

    @Test func certifiedHeadForceFallbackStaysOutOfTheService() throws {
        #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(Self.testOnlyKey))
        #expect(
            LaunchAgent.passthroughEnvironment(from: [Self.testOnlyKey: "1"], injected: [])[Self.testOnlyKey]
                == nil)
        let source = [
            Self.testOnlyKey: "1",
            Self.parentKey: "1",
            Self.keys[0]: "1",
            Self.keys[1]: "1",
        ]
        let environment = try #require(Self.serviceEnvironment(source))
        #expect(environment[Self.testOnlyKey] == nil)
        #expect(environment[Self.parentKey] == "1")
        for key in Self.keys {
            #expect(environment[key] == "1", "\(key)")
        }
    }
}
