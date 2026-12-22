import Testing
@testable import ProviderCore

/// `DARKBLOOM_GEMMA4_CB_OPS` (SDK-read): the LaunchAgent forwards the
/// operator's value, `0` included, and the provider sets no default of its own.
@Suite("SDK Gemma command-buffer operations")
struct SDKGemmaCommandBufferOperationsTests {
    static let key = "DARKBLOOM_GEMMA4_CB_OPS"

    @Test func theKeyReachesTheInstalledService() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["100", "400", "0"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [Self.key: value], injected: [])[Self.key] == value)
        }
    }

    static let diagnostics = ["DARKBLOOM_GEMMA4_IDLE_WAKE", "DARKBLOOM_GEMMA4_PARALLEL_ARGMAX",
                              "DARKBLOOM_GEMMA4_RECT_ATTENTION"]

    @Test(arguments: Self.diagnostics)
    func diagnosticDoesNotInjectMaster(_ key: String) {
        let master = "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY"
        for value in ["0", "1"] {
            let forwarded = LaunchAgent.passthroughEnvironment(from: [key: value])
            #expect(forwarded[key] == value)
            #expect(forwarded[master] == nil)
            let rollback = LaunchAgent.passthroughEnvironment(from: [key: value, master: "0"])
            #expect(rollback[key] == value && rollback[master] == "0")
        }
    }

    @Test func verifySwitchPreservesOptInAndFullRollback() {
        let key = "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY"
        for value in ["0", "1"] {
            let plist = LaunchAgent.makeServicePlist(
                label: LaunchAgent.label, programArguments: ["/test/darkbloom", "start", "--foreground"],
                logPath: "/test/provider.log", environment: [key: value, Self.key: "400"])
            let forwarded = plist["EnvironmentVariables"] as? [String: String]
            #expect(forwarded?[key] == value)
            #expect(forwarded?[Self.key] == "400")
        }
    }

    @Test func theProviderSetsNoDefault() {
        for key in Self.diagnostics + [Self.key, "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY", "DARKBLOOM_QWEN4_MIXED_PREFILL_LAYERS"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil)
            for chip in ["Apple M5 Ultra", "Apple M5 Max", "Apple M5 Pro"] {
                #expect(!SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip).contains(key))
            }
        }
    }
}
