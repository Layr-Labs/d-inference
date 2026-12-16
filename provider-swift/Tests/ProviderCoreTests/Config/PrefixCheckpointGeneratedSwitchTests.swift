import Testing

@testable import ProviderCore

/// `DARKBLOOM_PREFIX_CHECKPOINT_GENERATED` is read once by the SDK and at
/// store build / sequencer construction by the provider. The operator's value
/// must reach an installed service too, at the same words both parsers accept.
@Suite("Terminal generated-token checkpoint switch")
struct PrefixCheckpointGeneratedSwitchTests {
    static let key = "DARKBLOOM_PREFIX_CHECKPOINT_GENERATED"

    @Test func theParserMatchesTheSDKTruthTable() {
        #expect(SSDPrefixCachePolicy.terminalGeneratedCheckpointFlag == Self.key)
        for raw in [nil, "", " ", "0", "false", "FALSE", "no", "off", "2", "maybe"] as [String?] {
            #expect(
                !SSDPrefixCachePolicy.terminalGeneratedCheckpoint(
                    environment: [Self.key: raw ?? ""]),
                "\(String(describing: raw))")
        }
        #expect(!SSDPrefixCachePolicy.terminalGeneratedCheckpoint(environment: [:]))
        for raw in ["1", "true", "TRUE", " yes ", "on", "\nOn\t"] {
            #expect(
                SSDPrefixCachePolicy.terminalGeneratedCheckpoint(environment: [Self.key: raw]),
                raw)
        }
    }

    @Test func theLaunchAgentForwardsTheOperatorsValue() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for raw in ["1", "true", " yes ", "on", "0", "off", "bogus"] {
            let forwarded = LaunchAgent.passthroughEnvironment(
                from: [Self.key: raw], injected: [], qwen4ResidencyProjected: false)
            #expect(forwarded[Self.key] == raw, raw)
            #expect(
                SSDPrefixCachePolicy.terminalGeneratedCheckpoint(environment: forwarded)
                    == SSDPrefixCachePolicy.terminalGeneratedCheckpoint(
                        environment: [Self.key: raw]),
                "foreground and installed service agree for \(raw)")
        }
        let empty = LaunchAgent.passthroughEnvironment(
            from: [Self.key: ""], injected: [], qwen4ResidencyProjected: false)
        #expect(empty[Self.key] == nil)
        #expect(
            SSDPrefixCachePolicy.terminalGeneratedCheckpoint(environment: empty)
                == SSDPrefixCachePolicy.terminalGeneratedCheckpoint(
                    environment: [Self.key: ""]))
    }
}
