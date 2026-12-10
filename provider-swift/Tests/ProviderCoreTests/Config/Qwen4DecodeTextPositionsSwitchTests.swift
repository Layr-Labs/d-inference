import Testing

@testable import ProviderCore

/// Qwen4's decode text-positions opt-in (`DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS`,
/// read once per process by the SDK): off by default, and an operator switch,
/// so the installed service receives its value, an on word included. It is not
/// a reviewed kill switch, whose forwarding keeps only restoring values.
@Suite("Qwen4 decode text positions switch")
struct Qwen4DecodeTextPositionsSwitchTests {
    static let key = "DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS"

    @Test func offByDefault() {
        #expect(!SDKFeatureDefaults.onByDefault.contains(Self.key))
        #expect(SDKFeatureDefaults.plan(environment: [:]).set[Self.key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [:], injected: [])[Self.key] == nil)
    }

    @Test func anOperatorsValueReachesTheInstalledService() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["1", "on", "true", "yes", "0", "off"] {
            #expect(
                LaunchAgent.passthroughEnvironment(from: [Self.key: value], injected: [])[Self.key] == value,
                "\(value)")
        }
    }

    @Test func itIsNotAKillSwitch() {
        #expect(!Qwen4KillSwitches.all.contains { $0.key == Self.key })
    }
}
