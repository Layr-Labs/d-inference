// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// O1-LM's Gemma 4 certified-head v2 sub-switches (SDK-read, once per
/// process, inside the default-off `DARKBLOOM_GEMMA4_CERTIFIED_HEAD` gate):
/// the LaunchAgent forwards the operator's value verbatim (empty dropped,
/// unset absent) through the default injected set and the service plist, and
/// the provider invents no default. `Gemma4KillSwitches` keeps reviewed
/// serving profiles only for `.offWord` off words (`0`/`false`/`no`/`off`,
/// trimmed, case-insensitive); on values and any other explicit value drop
/// them. The pinned SDK (`204a5658`) has only the v1 gate, so SDK truthy
/// parsing is mirrored in this test (`1`/`true`/`yes`/`on`, trimmed,
/// case-insensitive) rather than called; a real SDK integration test comes
/// with the v2 pin bump. `_FORCE_FALLBACK` (used by tests and benchmarks) is
/// never forwarded.
@Suite("SDK Gemma 4 certified-head v2 forwarding")
struct Gemma4CertifiedHeadV2ForwardingTests {
    static let keys = [
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW",
        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE",
    ]
    static let parentKey = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD"
    static let testOnlyKey = "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK"
    static let unrelatedKey = "DARKBLOOM_CERTIFIED_HEAD_V2_UNRELATED_TEST_KEY"
    static let forwardedKeys = [parentKey] + keys
    static let reviewedValues = ["1", "true", "yes", "on", "0", "false", "no", "off"]
    static let verbatimValues = reviewedValues + [" 1 ", " On ", "TRUE", "FALSE", "2", "garbage"]

    static func servicePlist(_ environment: [String: String]) -> [String: Any] {
        LaunchAgent.makeServicePlist(
            label: LaunchAgent.label,
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/darkbloom-certhead-v2-test.log",
            environment: environment)
    }

    static func serviceEnvironment(_ environment: [String: String]) -> [String: String]? {
        servicePlist(environment)["EnvironmentVariables"] as? [String: String]
    }

    /// Independent expected map for the installed service: only non-empty
    /// values of the three allowlisted keys, never the test-only or unrelated
    /// keys. Does not call the forwarder.
    static func expectedInstalledEnvironment(_ source: [String: String]) -> [String: String] {
        var expected: [String: String] = [:]
        for key in forwardedKeys {
            if let value = source[key], !value.isEmpty {
                expected[key] = value
            }
        }
        return expected
    }

    /// Mirrors the SDK's `Gemma4CertifiedHeadGate.parse` truthy words because
    /// the pinned SDK lacks the v2 gate; replaced by an SDK call after the pin
    /// bump.
    static func mirroredSDKTruthy(_ raw: String?) -> Bool {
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
            for value in ["1", "on", "TRUE", "yes", "2", "garbage"] {
                #expect(!entry.restores(value), "\(key)=\(value)")
                #expect(
                    !ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: value]),
                    "\(key)=\(value)")
            }
            // Empty is off for the SDK parser, but it is not an off word for
            // reviewed-profile eligibility; pre-existing `.offWord` behavior
            // shared with the parent switch.
            #expect(!entry.restores(""), "\(key)=empty")
            #expect(
                !ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: ""]),
                "\(key)=empty")
        }
    }

    /// Documents the known foreground/installed divergence for a present but
    /// empty value: the LaunchAgent drops it from the installed-service
    /// plist, leaving the installed environment profile-keeping, while a
    /// foreground process sees `KEY=""` and drops a reviewed serving profile.
    /// Both are off for the SDK truthy parse. Latent while
    /// `ServingPerformanceProfiles.reviewed` is empty.
    @Test func emptyValueDivergesOnlyForForegroundProfileEligibility() {
        for key in [Self.parentKey] + Self.keys {
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: ""]), "\(key)")
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: "0"]), "\(key)")
            #expect(
                LaunchAgent.passthroughEnvironment(from: [key: ""], injected: [])[key] == nil,
                "\(key)")
            #expect(Self.serviceEnvironment([key: ""]) == nil, "\(key)")
            #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([:]), "\(key)")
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
            for value in Self.verbatimValues {
                let forwarded = LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])
                #expect(forwarded[key] == value, "\(key)=\(value)")
            }
            #expect(LaunchAgent.passthroughEnvironment(from: [:], injected: [])[key] == nil, "\(key) unset")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: ""], injected: [])[key] == nil, "\(key) empty")
        }
        #expect(
            LaunchAgent.passthroughEnvironment(from: [Self.testOnlyKey: "1"], injected: [])[Self.testOnlyKey]
                == nil)
        #expect(
            LaunchAgent.passthroughEnvironment(from: [Self.unrelatedKey: "1"], injected: [])[Self.unrelatedKey]
                == nil)
    }

    @Test func installedServicePlistCarriesVerbatimValuesAndRoundTripsXML() throws {
        for key in Self.keys {
            for value in Self.verbatimValues {
                let environment = Self.serviceEnvironment([key: value])
                #expect(environment?[key] == value, "\(key)=\(value)")
            }
            // Empty is dropped by passthroughEnvironment/makeServicePlist, so
            // the installed service sees no key (off for the SDK parse, and
            // profile-keeping). A foreground process with the variable present
            // and empty sees an override that drops a reviewed serving profile
            // (pre-existing `.offWord` behavior; see the divergence test).
            #expect(Self.serviceEnvironment([:]) == nil, "\(key) unset")
            #expect(Self.serviceEnvironment([key: ""]) == nil, "\(key) empty")
        }
        let plist = Self.servicePlist([
            Self.parentKey: "true",
            Self.keys[0]: " On ",
            Self.keys[1]: "2",
            Self.testOnlyKey: "1",
            Self.unrelatedKey: "1",
        ])
        let encoded = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let decoded = try #require(
            try PropertyListSerialization.propertyList(from: encoded, format: nil) as? [String: Any])
        let environment = try #require(decoded["EnvironmentVariables"] as? [String: String])
        #expect(environment[Self.parentKey] == "true")
        #expect(environment[Self.keys[0]] == " On ")
        #expect(environment[Self.keys[1]] == "2")
        #expect(environment[Self.testOnlyKey] == nil)
        #expect(environment[Self.unrelatedKey] == nil)
    }

    @Test func foregroundAndInstalledServiceAgree() {
        let values: [String?] = [nil, "", "0", "1", "off", "on", "true", "false", "yes", "no"]
        var checked = 0
        for parent in values {
            for multiRow in values {
                for temperature in values {
                    var source: [String: String] = [
                        Self.testOnlyKey: "1",
                        Self.unrelatedKey: "1",
                    ]
                    if let parent { source[Self.parentKey] = parent }
                    if let multiRow { source[Self.keys[0]] = multiRow }
                    if let temperature { source[Self.keys[1]] = temperature }

                    // Explicit expected map derived without calling the
                    // forwarder: present non-empty allowlisted values survive,
                    // empty/unset and non-allowlisted keys do not.
                    let expected = Self.expectedInstalledEnvironment(source)
                    let forwarded = LaunchAgent.passthroughEnvironment(from: source, injected: [])
                    let installed = Self.serviceEnvironment(source) ?? [:]
                    let plist = Self.servicePlist(source)

                    #expect(forwarded == expected, "\(source)")
                    #expect(installed == expected, "\(source)")
                    #expect(installed[Self.testOnlyKey] == nil, "\(source)")
                    #expect(installed[Self.unrelatedKey] == nil, "\(source)")
                    if expected.isEmpty {
                        #expect(plist["EnvironmentVariables"] == nil, "\(source)")
                    }
                    for key in Self.forwardedKeys {
                        #expect(installed[key] == expected[key], "\(key) \(source)")
                        #expect(
                            (installed[key] != nil) == (expected[key] != nil),
                            "\(key) presence \(source)")
                        // Mirrored SDK truthy parser: the installed plist sees
                        // the same on/off decision as the foreground source.
                        #expect(
                            Self.mirroredSDKTruthy(installed[key]) == Self.mirroredSDKTruthy(source[key]),
                            "\(key) truthy \(source)")
                    }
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
            Self.unrelatedKey: "1",
            Self.parentKey: "1",
            Self.keys[0]: "1",
            Self.keys[1]: "1",
        ]
        let environment = try #require(Self.serviceEnvironment(source))
        #expect(environment[Self.testOnlyKey] == nil)
        #expect(environment[Self.unrelatedKey] == nil)
        #expect(environment[Self.parentKey] == "1")
        for key in Self.keys {
            #expect(environment[key] == "1", "\(key)")
        }
    }
}
