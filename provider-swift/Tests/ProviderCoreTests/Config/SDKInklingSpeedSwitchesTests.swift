import Testing
@testable import ProviderCore

/// The SDK reads these Inkling 2 speed switches once per process. Each rollback must
/// reach a background provider too, so the LaunchAgent forwards the operator's
/// value.
@Suite("SDK Inkling 2 speed switches reach the LaunchAgent")
struct SDKInklingSpeedSwitchesTests {
    @Test(arguments: [
        "DARKBLOOM_INKLING2_MTP_CB_OPS",
        "DARKBLOOM_INKLING2_DECODE_CB_OPS",
        "DARKBLOOM_INKLING2_GATE_FEW",
        "DARKBLOOM_INKLING2_CERTIFIED_VERIFY",
        "DARKBLOOM_INKLING2_CERTIFIED_BAN",
        "DARKBLOOM_INKLING2_CERTIFIED_HEAD",
        "DARKBLOOM_INKLING2_MIXDOWN_OUTS",
        "DARKBLOOM_INKLING2_DSPARK_SDPA_DIRECT",
        "DARKBLOOM_INKLING2_PREP_ANY_LENGTH",
        "DARKBLOOM_INKLING2_ROW_SKIP",
        "DARKBLOOM_INKLING2_SIBLING_VERIFY",
        "DARKBLOOM_INKLING2_POST_VERIFY_OVERLAP",
        "DARKBLOOM_INKLING2_DSPARK_POST_VERIFY_SPEC",
        "DARKBLOOM_CBV2_MTP_CERTIFIED_VERIFY",
        "DARKBLOOM_CBV2_MTP_POST_VERIFY_SPEC",
        "DARKBLOOM_INKLING2_MTP_CB_MB",
        "DARKBLOOM_PREWARM_ALL",
        "DARKBLOOM_PREWARM_PROMPT_ROWS",
        "DARKBLOOM_INKLING2_BOUNDED_PREFILL",
        "DARKBLOOM_PREFIX_CHECKPOINT_STRIDE",
    ])
    func rollbackIsForwarded(key: String) {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }
}
