// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// W16-02: explicit default-OFF production-gated arms for
/// `DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH=1`,
/// `DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH=1`,
/// `DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE=1`, the W12E overlay arm
/// (`DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE=32` +
/// `DARKBLOOM_QWEN4_QSA_POOLED_OVERLAY=1`), the W17-15 SB20 lossless decode
/// arm (`DARKBLOOM_QWEN4_DECODE_MOE_SB20=1`), and the W23-01 GQA 8 QSA
/// de-padding arm (`DARKBLOOM_QWEN4_QSA_GQA8_DEPAD=1`).
@Suite("W16-02 production-gated Qwen4 arms")
struct Qwen4ProductionArmsTests {
    typealias Arms = Qwen4ExpProductionArms
    static let model = "qwen4_moe"
    static let gpu = "Apple M5 Ultra"

    static func forwarded(_ environment: [String: String]) -> [String: String] {
        LaunchAgent.passthroughEnvironment(
            from: environment, injected: [], qwen4ResidencyProjected: false)
    }

    static func active(_ environment: [String: String]) -> [String: Bool] {
        [
            "cohort": Arms.cohortDepthOneActive(
                environment: environment, modelType: model, gpu: gpu),
            "verify": Arms.sparseVerifyBatchActive(
                environment: environment, modelType: model, gpu: gpu),
            "wide": Arms.sparseSelectWideActive(
                environment: environment, modelType: model, gpu: gpu),
            "overlay": Arms.w12eOverlayActive(
                environment: environment, modelType: model, gpu: gpu),
            "sb20": Arms.sb20DecodeActive(
                environment: environment, modelType: model, gpu: gpu),
            "depad": Arms.qsaGQA8DepadActive(
                environment: environment, modelType: model, gpu: gpu,
                architecture: "applegpu_g17d"),
        ]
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

    @Test func keysAndReviewedValuesArePinned() {
        #expect(Arms.cohortDepthKey == "DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH")
        #expect(Arms.cohortRowsKey == "DARKBLOOM_QWEN4_MTP_COHORT_MAX_ROWS")
        #expect(Arms.sparseVerifyKey == "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH")
        #expect(Arms.sparseSelectWideKey == "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE")
        #expect(Arms.headpackScoreKey == "DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE")
        #expect(Arms.pooledOverlayKey == "DARKBLOOM_QWEN4_QSA_POOLED_OVERLAY")
        #expect(Arms.sb20DecodeKey == "DARKBLOOM_QWEN4_DECODE_MOE_SB20")
        #expect(Arms.qsaGQA8DepadKey == "DARKBLOOM_QWEN4_QSA_GQA8_DEPAD")
        #expect(Arms.managedKeys == Set([
            Arms.cohortDepthKey, Arms.sparseVerifyKey, Arms.sparseSelectWideKey,
            Arms.headpackScoreKey, Arms.pooledOverlayKey, Arms.sb20DecodeKey,
            Arms.qsaGQA8DepadKey,
        ]))
        #expect(Arms.qualifiedModelTypes == Set(["qwen4_moe", "qwen4_moe_text"]))
        #expect(Arms.qualifiedGPU == "Apple M5 Ultra")
        #expect(Arms.qualifiedArchitecture == "applegpu_g17d")
        #expect(Arms.reviewedCohortRows == "5")
    }

    @Test func forwardingWritesOnlyCanonicalReviewedOrRestoringValues() {
        let cases: [(key: String, canonical: [String], whitespace: [String: String], unreviewed: [String])] = [
            (Arms.cohortDepthKey, ["1"], [" 1 ": "1"], ["2", "-1", "true", "on", "bogus", ""]),
            (Arms.sparseVerifyKey, ["1"], [" 1 ": "1"], ["2", "true", "yes", "on", "bogus", ""]),
            (Arms.sparseSelectWideKey, ["1"], [" 1 ": "1"], ["2", "true", "yes", "on", "bogus", ""]),
            (Arms.headpackScoreKey, ["32", "64"], [" 32 ": "32", " 64 ": "64"],
             ["1", "true", "yes", "on", "16", "128", "bogus", ""]),
            (Arms.pooledOverlayKey, ["1"], [" 1 ": "1"], ["2", "true", "yes", "on", "bogus", ""]),
            (Arms.sb20DecodeKey, ["1"], [" 1 ": "1"],
             ["2", "true", "yes", "on", "race", "force", "bogus", ""]),
            (Arms.qsaGQA8DepadKey, ["1"], [" 1 ": "1"], ["2", "true", "yes", "on", "bogus", ""]),
        ]
        for item in cases {
            // Verify the SDK values for every key. The installed release keeps
            // cohort depth and sparse verify/select restore-only.
            if Qwen4KillSwitches.byKey[item.key] != nil {
                for on in item.canonical {
                    #expect(Arms.forwarding(from: [item.key: on])[item.key] == on)
                    #expect(Self.forwarded([item.key: on])[item.key] == nil)
                }
                for (raw, canonical) in item.whitespace {
                    #expect(Arms.forwarding(from: [item.key: raw])[item.key] == canonical)
                    #expect(Self.forwarded([item.key: raw])[item.key] == nil)
                }
                for raw in item.unreviewed {
                    #expect(Arms.forwarding(from: [item.key: raw])[item.key] == nil)
                    #expect(Self.forwarded([item.key: raw])[item.key] == nil)
                }
                #expect(Self.forwarded([item.key: "0"])[item.key] == "0")
                continue
            }
            for on in item.canonical {
                #expect(Arms.reviewedOnValue(key: item.key, raw: on) == on, "\(item.key)=\(on)")
                #expect(Self.forwarded([item.key: on]) == [item.key: on], "\(item.key)=\(on)")
            }
            for (raw, canonical) in item.whitespace {
                #expect(Arms.reviewedOnValue(key: item.key, raw: raw) == canonical)
                #expect(Self.forwarded([item.key: raw]) == [item.key: canonical], "\(item.key)")
            }
            for off in ["0", "false", "no", "off", " OFF ", " 0 "] {
                #expect(Arms.reviewedOnValue(key: item.key, raw: off) == nil, "\(item.key)=\(off)")
                #expect(Arms.isRestoringValue(key: item.key, raw: off), "\(item.key)=\(off)")
                #expect(Arms.cacheIdentityValue(key: item.key, raw: off) == nil, "\(item.key)=\(off)")
                #expect(Self.forwarded([item.key: off]) == [item.key: "0"], "\(item.key)=\(off)")
            }
            for raw in item.unreviewed {
                #expect(Arms.reviewedOnValue(key: item.key, raw: raw) == nil, "\(item.key)=\(raw)")
                #expect(!Arms.isRestoringValue(key: item.key, raw: raw), "\(item.key)=\(raw)")
                #expect(Arms.cacheIdentityValue(key: item.key, raw: raw) == nil, "\(item.key)=\(raw)")
                #expect(Self.forwarded([item.key: raw])[item.key] == nil, "\(item.key)=\(raw)")
            }
        }
    }

    @Test func nearNamesAndLegacyAliasesAreNotForwarded() {
        let environment: [String: String] = [
            Arms.cohortDepthKey + "_MAX": "1",
            Arms.sparseVerifyKey + "2": "1",
            Arms.sparseSelectWideKey + "_MAX": "1",
            Arms.headpackScoreKey + "2": "32",
            Arms.pooledOverlayKey + "2": "1",
            Arms.sb20DecodeKey + "_MAX": "1",
            "DARKBLOOM_QWEN4_MOE_SB20": "1",
            "DARKBLOOM_QWEN4_MOE_FRONT_SB20": "1",
            Arms.qsaGQA8DepadKey + "2": "1",
            Arms.cohortDepthKey.lowercased(): "1",
            "W7F_POOLED_OVERLAY": "1",
            "W7F_SCORE_HEADPACK4": "1",
            "W7F_SCORE_HEADPACK4_64": "1",
        ]
        let installed = Self.forwarded(environment)
        for (key, _) in environment {
            #expect(installed[key] == nil, "\(key)")
        }
    }

    @Test func launchAgentAndPlistCarryOnlyReviewedArmValues() {
        let environment: [String: String] = [
            Arms.cohortDepthKey: "1",
            Arms.cohortRowsKey: "5",
            Arms.sparseVerifyKey: "1",
            Arms.sparseSelectWideKey: "1",
            Arms.headpackScoreKey: "32",
            Arms.pooledOverlayKey: "1",
            Arms.sb20DecodeKey: "1",
            Arms.qsaGQA8DepadKey: "1",
            Arms.sparseVerifyKey + "_MAX": "1",
        ]
        let installed = Self.forwarded(environment)
        for (key, value) in [
            (Arms.cohortRowsKey, "5"),
            (Arms.headpackScoreKey, "32"), (Arms.pooledOverlayKey, "1"),
            (Arms.sb20DecodeKey, "1"),
            (Arms.qsaGQA8DepadKey, "1"),
        ] {
            #expect(installed[key] == value, "\(key)")
        }
        #expect(installed[Arms.sparseVerifyKey + "_MAX"] == nil)
        #expect(installed[Arms.sb20DecodeKey + "_MAX"] == nil)
        #expect(installed[Arms.qsaGQA8DepadKey + "2"] == nil)
        for key in [Arms.cohortDepthKey, Arms.sparseVerifyKey, Arms.sparseSelectWideKey] {
            #expect(installed[key] == nil)
        }
        #expect(installed.count == 5)

        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.test.w16-02",
            programArguments: ["/bin/true", "start", "--foreground"],
            logPath: "/tmp/w16-02-test.log",
            environment: environment)
        let plistEnvironment = plist["EnvironmentVariables"] as? [String: String] ?? [:]
        for key in Arms.managedKeys {
            #expect(plistEnvironment[key] == installed[key], "\(key)")
        }
        #expect(plistEnvironment[Arms.cohortRowsKey] == "5")
        // Plist regeneration without the keys restores the parent path: no
        // managed key remains.
        let rolledBack = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.test.w16-02",
            programArguments: ["/bin/true", "start", "--foreground"],
            logPath: "/tmp/w16-02-test.log",
            environment: [:])
        let rolledEnvironment = rolledBack["EnvironmentVariables"] as? [String: String] ?? [:]
        for key in Arms.managedKeys {
            #expect(rolledEnvironment[key] == nil, "\(key)")
        }
    }

    @Test func foregroundAndInstalledBehaviorUsesReleaseCacheIdentity() throws {
        let values = ["1", "32", "64", "0", "off", " OFF ", " 1 ", " 32 ", "2", "true", "bogus", ""]
        let keys = [Arms.headpackScoreKey, Arms.pooledOverlayKey, Arms.sb20DecodeKey,
                    Arms.qsaGQA8DepadKey]
        for key in keys {
            for raw in values {
                let foreground = [key: raw]
                let installed = Self.forwarded(foreground)
                #expect(Self.active(foreground) == Self.active(installed), "\(key)=\(raw)")
                // Persisted values can be canonicalized. Preserve exact slot and
                // process fingerprints, even if the parent kernel would also run.
                if foreground == installed {
                    #expect(Self.fingerprint(environment: foreground) == Self.fingerprint(environment: installed))
                    #expect(Self.fingerprint(process: foreground) == Self.fingerprint(process: installed))
                } else {
                    #expect(Self.fingerprint(environment: foreground) != Self.fingerprint(environment: installed))
                    #expect(Self.fingerprint(process: foreground) != Self.fingerprint(process: installed))
                }
            }
        }
        for rows in ["5", "4", "2", " 5 ", "0"] {
            for depth in ["1", "0", "off", " 1 ", "2"] {
                let foreground = [Arms.cohortDepthKey: depth, Arms.cohortRowsKey: rows]
                let installed = Self.forwarded(foreground)
                let expectedRows: String? = ["2", "4", "5"].contains(rows) ? rows : nil
                #expect(installed[Arms.cohortRowsKey] == expectedRows)
                #expect(Self.active(installed)["cohort"] == false)
                if depth == "0" {
                    #expect(installed[Arms.cohortDepthKey] == "0")
                } else {
                    #expect(installed[Arms.cohortDepthKey] == nil)
                }
            }
        }
    }

    @Test func armsAreDefaultOffAndRequireExactReviewedScopeAndPrerequisites() {
        #expect(!Self.active([:]).values.contains(true))
        let fullE: [String: String] = [
            Arms.cohortRowsKey: "5", Arms.cohortDepthKey: "1",
            Arms.sparseVerifyKey: "1", Arms.sparseSelectWideKey: "1",
            Arms.sb20DecodeKey: "1", Arms.qsaGQA8DepadKey: "1",
        ]
        #expect(Arms.cohortDepthOneActive(
            environment: fullE, modelType: "qwen4_moe", gpu: "Apple M5 Ultra"))
        #expect(Arms.cohortDepthOneActive(
            environment: fullE, modelType: "qwen4_moe_text", gpu: "Apple M5 Ultra"))
        #expect(Arms.sparseVerifyBatchActive(
            environment: fullE, modelType: "qwen4_moe", gpu: "Apple M5 Ultra"))
        #expect(Arms.sparseSelectWideActive(
            environment: fullE, modelType: "qwen4_moe_text", gpu: "Apple M5 Ultra"))
        #expect(Arms.sb20DecodeActive(
            environment: fullE, modelType: "qwen4_moe", gpu: "Apple M5 Ultra"))
        #expect(Arms.sb20DecodeActive(
            environment: fullE, modelType: "qwen4_moe_text", gpu: "Apple M5 Ultra"))
        // Model scope: exact A3B model types only.
        for modelType in ["qwen4_moe_mtp", "qwen4_exp", "qwen4_exp_text", "qwen3_moe", "", nil] {
            #expect(!Arms.cohortDepthOneActive(
                environment: fullE, modelType: modelType, gpu: "Apple M5 Ultra"), "\(modelType ?? "nil")")
            #expect(!Arms.sparseVerifyBatchActive(
                environment: fullE, modelType: modelType, gpu: "Apple M5 Ultra"), "\(modelType ?? "nil")")
            #expect(!Arms.sparseSelectWideActive(
                environment: fullE, modelType: modelType, gpu: "Apple M5 Ultra"), "\(modelType ?? "nil")")
            #expect(!Arms.sb20DecodeActive(
                environment: fullE, modelType: modelType, gpu: "Apple M5 Ultra"), "\(modelType ?? "nil")")
            #expect(!Arms.qsaGQA8DepadActive(
                environment: fullE, modelType: modelType, gpu: "Apple M5 Ultra",
                architecture: "applegpu_g17d"), "\(modelType ?? "nil")")
        }
        // Chip scope: Apple M5 Ultra only; M5 Max g17s and unknown chips fall back.
        for gpu in ["Apple M5 Max", "Apple M5", "Apple M5 Pro", "applegpu_g17d", ""] {
            #expect(!Arms.cohortDepthOneActive(environment: fullE, modelType: "qwen4_moe", gpu: gpu), "\(gpu)")
            #expect(!Arms.sparseVerifyBatchActive(environment: fullE, modelType: "qwen4_moe", gpu: gpu), "\(gpu)")
            #expect(!Arms.sparseSelectWideActive(environment: fullE, modelType: "qwen4_moe", gpu: gpu), "\(gpu)")
            #expect(!Arms.sb20DecodeActive(environment: fullE, modelType: "qwen4_moe", gpu: gpu), "\(gpu)")
            #expect(Arms.headpackVariant(environment: [Arms.headpackScoreKey: "32"], gpu: gpu) == nil, "\(gpu)")
            #expect(!Arms.w12eOverlayActive(
                environment: [Arms.headpackScoreKey: "32", Arms.pooledOverlayKey: "1"],
                modelType: "qwen4_moe", gpu: gpu), "\(gpu)")
            #expect(!Arms.qsaGQA8DepadActive(
                environment: [Arms.qsaGQA8DepadKey: "1"],
                modelType: "qwen4_moe", gpu: gpu, architecture: "applegpu_g17d"), "\(gpu)")
        }
        #expect(Arms.qsaGQA8DepadActive(
            environment: [Arms.qsaGQA8DepadKey: "1"], modelType: "qwen4_moe",
            gpu: "Apple M5 Ultra", architecture: "applegpu_g17d"))
        #expect(!Arms.qsaGQA8DepadActive(
            environment: [Arms.qsaGQA8DepadKey: "1"], modelType: "qwen4_moe",
            gpu: "Apple M5 Ultra", architecture: "applegpu_g17s"))
        // Cohort depth requires the exact reviewed rows pair.
        for rows in ["4", " 5 ", "05", "0", ""] {
            #expect(!Arms.cohortDepthOneActive(
                environment: [Arms.cohortDepthKey: "1", Arms.cohortRowsKey: rows],
                modelType: "qwen4_moe", gpu: "Apple M5 Ultra"), "\(rows)")
        }
        #expect(!Arms.cohortDepthOneActive(
            environment: [Arms.cohortDepthKey: "1"], modelType: "qwen4_moe", gpu: "Apple M5 Ultra"))
        // W12E overlay arm is the exact 32 + 1 pair on the qualified scope.
        let overlayPair = [Arms.headpackScoreKey: "32", Arms.pooledOverlayKey: "1"]
        #expect(Arms.w12eOverlayActive(
            environment: overlayPair, modelType: "qwen4_moe", gpu: "Apple M5 Ultra"))
        #expect(Arms.w12eOverlayActive(
            environment: overlayPair, modelType: "qwen4_moe_text", gpu: "Apple M5 Ultra"))
        #expect(!Arms.w12eOverlayActive(
            environment: overlayPair, modelType: "qwen4_moe_mtp", gpu: "Apple M5 Ultra"))
        for env in [
            [Arms.headpackScoreKey: "64", Arms.pooledOverlayKey: "1"],
            [Arms.headpackScoreKey: "32"],
            [Arms.pooledOverlayKey: "1"],
            [Arms.headpackScoreKey: "32", Arms.pooledOverlayKey: "0"],
            [Arms.headpackScoreKey: "1", Arms.pooledOverlayKey: "1"],
        ] {
            #expect(!Arms.w12eOverlayActive(
                environment: env, modelType: "qwen4_moe", gpu: "Apple M5 Ultra"), "\(env)")
        }
        #expect(Arms.headpackVariant(environment: [Arms.headpackScoreKey: "32"], gpu: "Apple M5 Ultra") == 32)
        #expect(Arms.headpackVariant(environment: [Arms.headpackScoreKey: "64"], gpu: "Apple M5 Ultra") == 64)
        #expect(Arms.headpackVariant(environment: [Arms.headpackScoreKey: "1"], gpu: "Apple M5 Ultra") == nil)
        #expect(Arms.headpackVariant(environment: [Arms.headpackScoreKey: "true"], gpu: "Apple M5 Ultra") == nil)
    }

    @Test func releaseNeverUsesAReviewedProfileForExplicitTuning() {
        for key in [Arms.cohortDepthKey, Arms.sparseVerifyKey, Arms.sparseSelectWideKey,
                    Arms.headpackScoreKey, Arms.pooledOverlayKey, Arms.sb20DecodeKey,
                    Arms.qsaGQA8DepadKey] {
            let ons = key == Arms.headpackScoreKey ? ["32", "64"] : ["1"]
            for on in ons {
                #expect(Arms.keepsServingProfile(key: key, raw: on) == false, "\(key)=\(on)")
                #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: on], injected: []), "\(key)=\(on)")
            }
            for parent in ["0", "off", "bogus", ""] {
                #expect(Arms.keepsServingProfile(key: key, raw: parent) == true, "\(key)=\(parent)")
                let releaseAllows = Qwen4KillSwitches.keepsServingProfile(key: key, value: parent)
                #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent([key: parent], injected: []) == releaseAllows, "\(key)=\(parent)")
            }
        }
        #expect(Arms.keepsServingProfile(key: Arms.cohortRowsKey, raw: "5") == nil)
        #expect(Arms.cacheIdentityValue(key: Arms.cohortRowsKey, raw: "5") == "5")
    }

    @Test func managedCacheIdentityPreservesExplicitSettings() throws {
        let base = try #require(Self.fingerprint())
        #expect(base.count == 64)
        for key in [Arms.cohortDepthKey, Arms.sparseVerifyKey, Arms.sparseSelectWideKey,
                    Arms.headpackScoreKey, Arms.pooledOverlayKey, Arms.sb20DecodeKey,
                    Arms.qsaGQA8DepadKey] {
            let ons = key == Arms.headpackScoreKey ? ["32", "64"] : ["1"]
            for on in ons {
                let identity = try #require(Self.fingerprint(environment: [key: on]))
                #expect(identity != base, "\(key)=\(on)")
                let trimmed = try #require(Self.fingerprint(environment: [key: " \(on) "]))
                #expect(trimmed != identity, "\(key)=\(on) trimmed")
            }
            for parent in ["0", "false", "no", "off", "2", "true", "bogus", ""] {
                let identity = try #require(Self.fingerprint(environment: [key: parent]))
                #expect(identity != base, "\(key)=\(parent)")
            }
            let processOn = try #require(Self.fingerprint(process: [key: ons[0]]))
            #expect(processOn != base, "\(key) process")
            let processOff = try #require(Self.fingerprint(process: [key: "0"]))
            #expect(processOff != base, "\(key) process off")
        }
        if Arms.headpackScoreKey == "DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE" {
            let thirtyTwo = try #require(
                Self.fingerprint(environment: [Arms.headpackScoreKey: "32"]))
            let sixtyFour = try #require(
                Self.fingerprint(environment: [Arms.headpackScoreKey: "64"]))
            #expect(thirtyTwo != sixtyFour)
        }
    }
}
