import Foundation
import Testing

@testable import ProviderCore

/// W17-06 MTP verify-envelope prewarm (`DARKBLOOM_QWEN4_MTP_PREWARM_ENVELOPE`):
/// a default-OFF SDK-read switch forwarded by the LaunchAgent at any
/// non-empty value for SDK validation, never turned on by provider defaults.
struct W17MTPPrewarmForwardingTests {
    static let key = "DARKBLOOM_QWEN4_MTP_PREWARM_ENVELOPE"
    static func forwarded(_ key: String, _ value: String) -> String? {
        LaunchAgent.passthroughEnvironment(
            from: [key: value], injected: [], qwen4ResidencyProjected: false)[key]
    }

    @Test func theSwitchIsForwardedAndANearNameIsNot() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["0", "1", "true", "on", "bogus"] {
            #expect(Self.forwarded(Self.key, value) == value, "\(value)")
        }
        for unlisted in [
            "DARKBLOOM_QWEN4_MTP_PREWARM_ENVELOPE_MAX",
            "DARKBLOOM_QWEN4_MTP_PREWARM_ENVELOPE2",
            "DARKBLOOM_QWEN4_MTP_PREWARM_ENVELOPE_MIN",
            "DARKBLOOM_QWEN4_MTP_PREWARM",
            "darkbloom_qwen4_mtp_prewarm_envelope",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
        }
    }

    @Test func theSwitchStaysOffByDefault() {
        #expect(!SDKFeatureDefaults.onByDefault.contains(Self.key))
        #expect(!SDKFeatureDefaults.injectableKeys.contains(Self.key))
        #expect(SDKFeatureDefaults.plan(environment: [:]).set[Self.key] == nil)
        #expect(SDKFeatureDefaults.plan(environment: [Self.key: "1"]).set[Self.key] == nil)
        // A release-injected value is never the operator's and is not persisted.
        #expect(
            LaunchAgent.passthroughEnvironment(
                from: [Self.key: "1"], injected: [Self.key], qwen4ResidencyProjected: false)[
                Self.key] == nil)
    }

    /// Passthrough-only: the restoring `Qwen4KillSwitches` registry forwards
    /// only restoring values, so a default-OFF opt-in registered there could
    /// not persist its on word. `inferencePassthroughEnvKeys` sends any
    /// non-empty value to the installed service exactly as to the foreground.
    @Test func theSwitchForwardsOnToTheInstalledServiceLikeForeground() {
        #expect(Qwen4KillSwitches.byKey[Self.key] == nil)
        for value in ["1", "true", "yes", "on"] {
            #expect(Self.forwarded(Self.key, value) == value, "\(value)")
        }
        #expect(Self.forwarded(Self.key, "0") == "0")
    }
}
