// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// W24-01 (`DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN_CAP`): default OFF,
/// passthrough-only forwarding at any non-empty value, foreground and
/// installed-service parity, reviewed-profile drop and checkpoint-identity
/// behavior.
@Suite("W24-01 MTP small-plan cohort cap forwarding")
struct W24MTPSmallPlanCapForwardingTests {
    static let key = "DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN_CAP"

    static func forwarded(_ environment: [String: String]) -> [String: String] {
        LaunchAgent.passthroughEnvironment(
            from: environment, injected: [], qwen4ResidencyProjected: false)
    }

    static func fingerprint(environment: [String: String] = [:], process: [String: String] = [:])
        -> String?
    {
        PrefixCachePolicy.completeCheckpointIdentity(
            modelAggregateHash: String(repeating: "a", count: 64),
            promptContractID: String(repeating: "b", count: 64),
            binaryHash: String(repeating: "c", count: 64),
            loadedMetallibHash: String(repeating: "d", count: 64),
            osVersion: "test-os",
            mtpConfig: CBv2MTPConfig(enabled: true),
            assistantCodecID: "qwen-test-v1",
            environment: environment, processEnvironment: process)?.numericsFingerprint
    }

    @Test func theSwitchIsForwardedVerbatimAndANearNameIsNot() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        #expect(Qwen4KillSwitches.byKey[Self.key] == nil)
        for value in ["0", "1", "true", "yes", "on", "off", "bogus", " 1 "] {
            #expect(Self.forwarded([Self.key: value])[Self.key] == value, "\(value)")
        }
        #expect(Self.forwarded([Self.key: ""])[Self.key] == nil)
        for unlisted in [
            Self.key + "_MAX", Self.key + "2", Self.key + "_MIN",
            "DARKBLOOM_QWEN4_MTP_COHORT_SMALL_PLAN",
            "DARKBLOOM_QWEN4_MTP_COHORT_SMALL",
            Self.key.lowercased(),
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded([unlisted: "1"])[unlisted] == nil, "\(unlisted)")
        }
    }

    @Test func theSwitchStaysOffByDefaultAndReleaseInjectionIsNotPersisted() {
        #expect(!SDKFeatureDefaults.onByDefault.contains(Self.key))
        #expect(!SDKFeatureDefaults.injectableKeys.contains(Self.key))
        #expect(SDKFeatureDefaults.plan(environment: [:]).set[Self.key] == nil)
        #expect(SDKFeatureDefaults.plan(environment: [Self.key: "1"]).set[Self.key] == nil)
        #expect(
            LaunchAgent.passthroughEnvironment(
                from: [Self.key: "1"], injected: [Self.key], qwen4ResidencyProjected: false)[
                Self.key] == nil)
    }

    @Test func installedPlistCarriesTheValueAndRollbackRemovesIt() {
        let environment = [Self.key: "1"]
        let installed = Self.forwarded(environment)
        #expect(installed[Self.key] == "1")
        #expect(installed.count == 1)
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.test.w24-01",
            programArguments: ["/bin/true", "start", "--foreground"],
            logPath: "/tmp/w24-01-test.log",
            environment: environment)
        let plistEnvironment = plist["EnvironmentVariables"] as? [String: String] ?? [:]
        #expect(plistEnvironment[Self.key] == "1")
        for value in ["0", "off", "true"] {
            let plist = LaunchAgent.makeServicePlist(
                label: "io.darkbloom.test.w24-01",
                programArguments: ["/bin/true", "start", "--foreground"],
                logPath: "/tmp/w24-01-test.log",
                environment: [Self.key: value])
            let plistEnvironment = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(plistEnvironment[Self.key] == value, "\(value)")
        }
        // Plist regeneration without the key restores the parent path: no
        // key remains and the explicit off value still forwards verbatim.
        let rolledBack = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.test.w24-01",
            programArguments: ["/bin/true", "start", "--foreground"],
            logPath: "/tmp/w24-01-test.log",
            environment: [:])
        let rolledEnvironment = rolledBack["EnvironmentVariables"] as? [String: String] ?? [:]
        #expect(rolledEnvironment[Self.key] == nil)
        #expect(Self.forwarded([Self.key: "0"])[Self.key] == "0")
    }

    @Test func foregroundAndInstalledParityForProfileAndIdentity() {
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([:]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([Self.key: "1"]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([Self.key: "0"]))
        for raw in ["0", "1", "true", "yes", "on", "off", "bogus", " 1 "] {
            let foreground = [Self.key: raw]
            let installed = Self.forwarded(foreground)
            #expect(installed[Self.key] == raw, "\(raw)")
            #expect(
                ServingPerformanceProfiles.runtimeOverridesAreAbsent(foreground)
                    == ServingPerformanceProfiles.runtimeOverridesAreAbsent(installed),
                "\(raw)")
            #expect(
                Self.fingerprint(environment: foreground)
                    == Self.fingerprint(environment: installed), "\(raw)")
            #expect(
                Self.fingerprint(process: foreground)
                    == Self.fingerprint(process: installed), "\(raw)")
        }
        // The key is not normalized as a restoring word: any present value
        // enters the checkpoint numerics fingerprint, so cached state under
        // one presence/value is not restored under another and unset keeps
        // the parent identity.
        #expect(Self.fingerprint(environment: [:]) != nil)
        #expect(Self.fingerprint(environment: [Self.key: "1"]) != Self.fingerprint(environment: [:]))
        #expect(Self.fingerprint(environment: [Self.key: "0"]) != Self.fingerprint(environment: [:]))
        #expect(Self.fingerprint(process: [Self.key: "1"]) != Self.fingerprint(process: [:]))
    }
}
