import Testing
@testable import ProviderCore

/// The SDK reads two Inkling 2 speed switches once per process: the MTP-round
/// command buffers and the prefix-checkpoint stride. Each one's rollback must
/// reach a background provider too, so the LaunchAgent forwards the operator's
/// value.
@Suite("SDK Inkling 2 speed switches reach the LaunchAgent")
struct SDKInklingSpeedSwitchesTests {
    @Test(arguments: [
        "DARKBLOOM_INKLING2_MTP_CB_OPS",
        "DARKBLOOM_PREFIX_CHECKPOINT_STRIDE",
    ])
    func rollbackIsForwarded(key: String) {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }
}
