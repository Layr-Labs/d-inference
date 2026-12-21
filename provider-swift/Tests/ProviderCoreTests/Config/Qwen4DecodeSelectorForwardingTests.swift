import Testing

@testable import ProviderCore

/// The W15-09 Qwen4 decode-selector geometry switches are default OFF (or the
/// parent geometry), forwarded at any non-empty value, and near names are not
/// forwarded.
@Suite("Qwen4 decode selector switches reach the LaunchAgent")
struct Qwen4DecodeSelectorForwardingTests {
    static let keys = [
        "DARKBLOOM_QWEN4_QSA_WIDE_BN",
        "DARKBLOOM_QWEN4_QSA_WIDE_GROUPS",
        "DARKBLOOM_QWEN4_QSA_PACKED_SCORE",
    ]

    static func forwarded(_ key: String, _ value: String) -> String? {
        LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key]
    }

    @Test func theDecodeSelectorSwitchesAreForwardedAndNearNamesAreNot() {
        for key in Self.keys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            for value in ["0", "1", "2", "4", "8", "16", "32", "64", "bogus"] {
                #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
            }
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(key + "_MAX"), "\(key)")
            #expect(Self.forwarded(key + "2", "1") == nil, "\(key)")
            #expect(Self.forwarded(key.lowercased(), "1") == nil, "\(key)")
        }
    }

    @Test func theDecodeSelectorSwitchesAreOffByDefault() {
        for key in Self.keys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(!SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [key: "1"]).set[key] == nil, "\(key)")
            #expect(Self.forwarded(key, "") == nil, "\(key)")
            #expect(
                LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [key])[key]
                    == nil, "\(key)")
        }
    }

    /// Why these geometry keys are passthrough-only: `Qwen4KillSwitches`
    /// forwards only restoring values, while these keys carry explicit parent
    /// geometry (`WIDE_BN=32`, `WIDE_GROUPS=2`) and the packed-score on word.
    /// Passthrough forwards every non-empty value so foreground and the
    /// installed service read the same value; an explicit parent value is still
    /// a `DARKBLOOM_QWEN4_` override, drops the reviewed serving profile, and
    /// computes the same parent launch. With all keys unset the profile is kept
    /// and the parent geometry runs.
    @Test func theSwitchesArePassthroughOnlyAndExplicitParentValuesReachTheService() {
        for key in Self.keys {
            #expect(Qwen4KillSwitches.byKey[key] == nil, "\(key)")
            #expect(!Qwen4KillSwitches.all.contains { $0.key == key }, "\(key)")
        }
        for (key, value) in [
            ("DARKBLOOM_QWEN4_QSA_WIDE_BN", "8"),
            ("DARKBLOOM_QWEN4_QSA_WIDE_BN", "32"),
            ("DARKBLOOM_QWEN4_QSA_WIDE_GROUPS", "1"),
            ("DARKBLOOM_QWEN4_QSA_WIDE_GROUPS", "2"),
            ("DARKBLOOM_QWEN4_QSA_PACKED_SCORE", "1"),
        ] {
            #expect(Self.forwarded(key, value) == value, "\(key)=\(value)")
        }
    }
}
