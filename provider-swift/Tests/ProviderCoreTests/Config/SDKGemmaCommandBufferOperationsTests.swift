import Testing
@testable import ProviderCore

/// `DARKBLOOM_GEMMA4_CB_OPS` (SDK-read): the LaunchAgent forwards the
/// operator's value, `0` included, and the provider sets no default of its own.
@Suite("SDK Gemma command-buffer operations")
struct SDKGemmaCommandBufferOperationsTests {
    static let key = "DARKBLOOM_GEMMA4_CB_OPS"

    @Test func theKeyReachesTheInstalledService() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["400", "0"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [Self.key: value], injected: [])[Self.key] == value)
        }
    }

    @Test func theProviderSetsNoDefault() {
        #expect(!SDKFeatureDefaults.onByDefault.contains(Self.key))
        #expect(SDKFeatureDefaults.plan(environment: [:]).set[Self.key] == nil)
    }
}
