// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// The reviewed native Qwen4 kill switches reach an installed service, only at
/// a value that restores the earlier path, and a kernel switch no longer costs
/// a reviewed serving profile.
@Suite("Qwen4 kill switches in the service")
struct Qwen4KillSwitchesTests {
    static let capacity: Set<String> = [
        "DARKBLOOM_QWEN4_BATCHED_QSA", "DARKBLOOM_QWEN4_MULTIROW", "DARKBLOOM_QWEN4_COMPANY_INVARIANT_PREFILL",
        "DARKBLOOM_QWEN4_MTP_COHORTS", "DARKBLOOM_QWEN4_MTP_ROW_WIDTHS", "DARKBLOOM_QWEN4_MTP_CHAINED_BASELINE",
        "DARKBLOOM_CBV2_MTP_CHAINED_PROBE", "DARKBLOOM_QWEN4_WIDE_PREFILL",
    ]
    /// Switches whose new behaviour removed something: `1` brings it back.
    static let restoreWithOne: Set<String> = [
        "DARKBLOOM_QWEN4_MTP_D3_BUMP", "DARKBLOOM_QWEN4_MTP_COPY_ROUNDS_AS_SAMPLES",
        "DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK",
    ]
    static let perModelMTPDefaults: Set<String> = [
        "DARKBLOOM_QWEN4_MTP_CONTEXT_COPY", "DARKBLOOM_QWEN4_MTP_COST_REFRESH", "DARKBLOOM_QWEN4_MTP_PRIME_TOKENS",
        "DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB", "DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB_ALL",
    ]
    /// Diagnostics (token-logging round logs, profilers, stage repeats, dumps),
    /// non-exact or experimental opt-ins, tuning knobs and test-only keys.
    static let neverForwarded = [
        "DARKBLOOM_QWEN4_MTP_ROUND_LOG", "DARKBLOOM_QWEN4_MTP_DRAFT_PROFILE", "DARKBLOOM_QWEN4_DECODE_PROFILE",
        "DARKBLOOM_QWEN4_PREFILL_PROFILE", "DARKBLOOM_QWEN4_STAGE_REPEAT", "DARKBLOOM_QWEN4_DUMP_DIR",
        "DARKBLOOM_QWEN4_DECODE_PROFILE_MAX_ROWS", "DARKBLOOM_QWEN4_QSA_NAX", "DARKBLOOM_QWEN4_GDN_PIPELINED",
        "DARKBLOOM_QWEN4_QSA_INDEXER_NAX", "DARKBLOOM_QWEN4_QMV_MULTI_TOKEN", "DARKBLOOM_QWEN4_A3B_PREFILL_TILES",
        "DARKBLOOM_QWEN4_LAYER_ASYNC_EVERY", "DARKBLOOM_QWEN4_GDN_VALUE_BLOCK", "DARKBLOOM_QWEN4_QSA_DECODE_GATHER",
        "DARKBLOOM_QWEN4_QMV_ANY_N", "DARKBLOOM_QWEN4_QMV_FORCE_FAST",
    ]

    @Test func theListIsReviewed() {
        let keys = Qwen4KillSwitches.all.map(\.key)
        #expect(keys.count == 74)
        #expect(Set(keys).count == keys.count)
        #expect(Set(Qwen4KillSwitches.all.filter(\.changesCapacity).map(\.key)) == Self.capacity)
        #expect(Set(Qwen4KillSwitches.all.filter { !$0.onByDefault }.map(\.key))
            == Self.perModelMTPDefaults.union(Self.restoreWithOne)
                .union(["DARKBLOOM_QWEN4_BATCHED_QSA", "DARKBLOOM_QWEN4_PREFILL_MIRROR"]))
        #expect(Set(Qwen4KillSwitches.all.filter { $0.restore == .onWord }.map(\.key)) == Self.restoreWithOne)
        for key in keys {
            #expect(key.hasPrefix("DARKBLOOM_QWEN4_") || key.hasPrefix("DARKBLOOM_CBV2_")
                || ["DARKBLOOM_RESPONSES_TEXT_FORMAT", "DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK"].contains(key), "\(key)")
        }
        for key in Self.neverForwarded { #expect(!keys.contains(key), "\(key)") }
    }

    @Test func restoringValuesAreForwardedAndNothingElse() {
        for entry in Qwen4KillSwitches.all {
            let key = entry.key
            let restoring = entry.restore == .onWord ? "1" : "0"
            let opposite = entry.restore == .onWord ? "0" : "1"
            #expect(LaunchAgent.passthroughEnvironment(from: [key: restoring], qwen4ResidencyProjected: false)[key]
                == restoring, "\(key)=\(restoring)")
            for other in [opposite, "", "2", "4096"] {
                #expect(LaunchAgent.passthroughEnvironment(from: [key: other], qwen4ResidencyProjected: false)[key]
                    == nil, "\(key)=\(other)")
            }
            for word in ["off", " OFF ", "false", "no"] {
                let forwarded = LaunchAgent.passthroughEnvironment(
                    from: [key: word], qwen4ResidencyProjected: false)[key]
                #expect(forwarded == (entry.restore == .offWord ? word : nil), "\(key)=\(word)")
            }
            for word in ["on", " TRUE ", "yes"] {
                let forwarded = LaunchAgent.passthroughEnvironment(
                    from: [key: word], qwen4ResidencyProjected: false)[key]
                #expect(forwarded == (entry.restore == .onWord ? word : nil), "\(key)=\(word)")
            }
        }
        // Exactly `0` for the switches the SDK compares raw.
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_GDN_FUSED_GATES"]?.restore == .zero)
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_MULTIROW_LAYER_ASYNC"]?.restore == .zero)
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_MTP_DRAFT_VOCAB"]?.restore == .offWord)
        #expect(Qwen4KillSwitches.byKey["DARKBLOOM_QWEN4_HC_WIDE_SPLIT"]?.restore == .zero)
        for key in Self.neverForwarded {
            for value in ["0", "1", "off"] {
                #expect(LaunchAgent.passthroughEnvironment(from: [key: value], qwen4ResidencyProjected: false)[key]
                    == nil, "\(key)=\(value)")
            }
        }
        // Several at once, beside the keys the allowlist already carries.
        let environment = ["DARKBLOOM_QWEN4_MULTIROW": "0", "DARKBLOOM_QWEN4_HC_FUSED": "off",
            "DARKBLOOM_QWEN4_MTP_ROUND_LOG": "1", "DARKBLOOM_QWEN4_NATIVE_ENCODER": "0"]
        let forwarded = LaunchAgent.passthroughEnvironment(from: environment, qwen4ResidencyProjected: false)
        #expect(forwarded["DARKBLOOM_QWEN4_MULTIROW"] == "0")
        #expect(forwarded["DARKBLOOM_QWEN4_HC_FUSED"] == "off")
        #expect(forwarded["DARKBLOOM_QWEN4_MTP_ROUND_LOG"] == nil)
        #expect(forwarded["DARKBLOOM_QWEN4_NATIVE_ENCODER"] == "0")
    }

    @Test func kernelSwitchesKeepReviewedProfilesAndCapacitySwitchesDropThem() {
        for entry in Qwen4KillSwitches.all where entry.key.hasPrefix("DARKBLOOM_QWEN4_")
            || entry.key.hasPrefix("DARKBLOOM_CBV2_") {
            let restoring = entry.restore == .onWord ? "1" : "0"
            let restored = ServingPerformanceProfiles.runtimeOverridesAreAbsent([entry.key: restoring])
            #expect(restored == !entry.changesCapacity, "\(entry.key)=\(restoring)")
            let opposite = entry.restore == .onWord ? "0" : "1"
            let other = ServingPerformanceProfiles.runtimeOverridesAreAbsent([entry.key: opposite])
            #expect(other == (!entry.changesCapacity && entry.onByDefault), "\(entry.key)=\(opposite)")
        }
        // A key outside both prefixes never touched the profile.
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(["DARKBLOOM_QWEN_GDN_FROZEN_TREE_WALK": "1"]))
        // A value that is neither the restore nor the default, an unlisted key
        // and a diagnostic still drop the profile.
        for environment in [["DARKBLOOM_QWEN4_MTP_PRIME_TOKENS": "2048"], ["DARKBLOOM_QWEN4_HC_FUSED": "2"],
                            ["DARKBLOOM_QWEN4_FUTURE_TUNING": "0"], ["DARKBLOOM_QWEN4_QSA_NAX": "1"],
                            ["DARKBLOOM_QWEN4_MTP_ROUND_LOG": "1"], ["DARKBLOOM_CBV2_FUTURE_TUNING": "0"]] {
            #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(environment), "\(environment)")
        }
        #expect(ServingPerformanceProfiles.runtimeOverridesAreAbsent(
            ["DARKBLOOM_QWEN4_GDN_FUSED_STEP": "0", "DARKBLOOM_QWEN4_HC_FUSED": "off", "DARKBLOOM_PREFIX_CACHE": "0"]))
        #expect(!ServingPerformanceProfiles.runtimeOverridesAreAbsent(
            ["DARKBLOOM_QWEN4_GDN_FUSED_STEP": "0", "DARKBLOOM_QWEN4_MULTIROW": "0"]))
    }
}
