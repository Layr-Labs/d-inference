import Testing

@testable import ProviderCore

/// Qwen4's decode text-positions switch (`DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS`,
/// read once per process by the SDK): on by default through
/// `SDKFeatureDefaults`, `0` turns it off, and an operator's value reaches the
/// installed service while the release's own `1` never is written there. It
/// is not a reviewed kill switch, whose forwarding keeps only restoring values.
@Suite("Qwen4 decode text positions switch")
struct Qwen4DecodeTextPositionsSwitchTests {
    static let key = "DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS"

    /// The ONE default-on test: unset, and an EMPTY value (counted as unset),
    /// both get the SDK's on word set explicitly by the release.
    @Test func onByDefaultWhenUnsetOrEmpty() {
        #expect(SDKFeatureDefaults.onByDefault.contains(Self.key))
        #expect(SDKFeatureDefaults.injectableKeys.contains(Self.key))
        #expect(SDKFeatureDefaults.plan(environment: [:]).set[Self.key] == "1")
        #expect(SDKFeatureDefaults.plan(environment: [Self.key: ""]).set[Self.key] == "1")
    }

    /// An EMPTY value is never written into a service plist (the LaunchAgent
    /// drops it), so the foreground process and the service agree.
    @Test func anEmptyValueIsNeverForwarded() {
        #expect(LaunchAgent.passthroughEnvironment(from: [Self.key: ""], injected: [])[Self.key] == nil)
    }

    /// Any other operator value is the operator's: the release injects nothing
    /// and the value reaches the service unchanged. The SDK reads ON only for
    /// `1`, `true`, `yes` or `on` (trimmed, any case; SDK test
    /// `theSwitchIsOffUnlessAnOnWord`), so these mean OFF.
    @Test func theseOperatorValuesMeanOff() {
        for value in ["0", "off", "false", "no", "OFF", " 0 ", "2", "disabled"] {
            #expect(SDKFeatureDefaults.plan(environment: [Self.key: value]).set[Self.key] == nil, "\(value)")
            #expect(
                LaunchAgent.passthroughEnvironment(from: [Self.key: value], injected: [])[Self.key] == value,
                "\(value)")
        }
    }

    @Test func anOperatorsZeroTurnsItOff() {
        #expect(SDKFeatureDefaults.plan(environment: [Self.key: "0"]).set[Self.key] == nil)
        #expect(LaunchAgent.passthroughEnvironment(from: [Self.key: "0"], injected: [])[Self.key] == "0")
    }

    @Test func anOperatorsValueReachesTheInstalledService() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["1", "on", "0", "off"] {
            #expect(
                LaunchAgent.passthroughEnvironment(from: [Self.key: value], injected: [])[Self.key] == value,
                "\(value)")
        }
        // The release's injected `1` is never written into a service plist.
        #expect(LaunchAgent.passthroughEnvironment(from: [Self.key: "1"], injected: [Self.key])[Self.key] == nil)
    }

    @Test func itIsNotAKillSwitch() {
        #expect(!Qwen4KillSwitches.all.contains { $0.key == Self.key })
    }
}
