import Testing

@testable import ProviderCore

/// `DARKBLOOM_PREFIX_CHECKPOINT_GENERATED` is read once by the SDK and at
/// store build / sequencer construction by the provider. The operator's value
/// must reach an installed service too, at the same words both parsers accept.
@Suite("Terminal generated-token checkpoint switch")
struct PrefixCheckpointGeneratedSwitchTests {
    static let key = "DARKBLOOM_PREFIX_CHECKPOINT_GENERATED"

    @Test func checkpointAndToolSettingsCoexistInServicePlist() {
        let duplicate = SSDPrefixCachePolicy.duplicateIdentityCacheFlag
        let stage = SSDPrefixCachePolicy.elevatedStageFlag
        let pair = "DARKBLOOM_PAIR_CACHE_ADVERTISEMENT"
        let schema = ToolSchemaNormalization.passthroughEnvironmentKey
        let slicing = "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS"
        for value: String? in [nil, "", "0", "false", "no", "off", "1", " TRUE "] {
            for layers in ["0", "2"] {
                var foreground = [slicing: layers]
                for key in [Self.key, duplicate, stage, pair, schema] { foreground[key] = value }
                let plist = LaunchAgent.makeServicePlist(
                    label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                    logPath: "/test/provider.log", environment: foreground)
                let service = plist["EnvironmentVariables"] as? [String: String] ?? [:]
                #expect(service[slicing] == layers)
                #expect(SSDPrefixCachePolicy.terminalGeneratedCheckpoint(environment: foreground)
                    == SSDPrefixCachePolicy.terminalGeneratedCheckpoint(environment: service))
                #expect(SSDPrefixCachePolicy.duplicateIdentityCache(environment: foreground)
                    == SSDPrefixCachePolicy.duplicateIdentityCache(environment: service))
                #expect(ToolSchemaNormalization.isPassthroughEnabled(foreground[schema])
                    == ToolSchemaNormalization.isPassthroughEnabled(service[schema]))
                for key in [stage, pair] { #expect((foreground[key] == "1") == (service[key] == "1")) }
            }
        }
    }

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
                "\(raw)")
        }
    }

    @Test func theLaunchAgentForwardsTheOperatorsValue() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for raw in ["1", "true", " yes ", "on", "0", "off", "bogus"] {
            let forwarded = LaunchAgent.passthroughEnvironment(
                from: [Self.key: raw], injected: [], qwen4ResidencyProjected: false)
            #expect(forwarded[Self.key] == raw, "\(raw)")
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
