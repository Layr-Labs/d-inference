import Testing
@testable import ProviderCore

/// The SDK's speed switches: the provider turns the measured ones on by
/// default (top-k-first sampling, the finishing-prompt lane) and leaves the
/// others off, Inkling 2 DSpark row blocks and Qwen4's finishing lane under
/// the fixed prefill grid included (no chip turns either on in this release).
/// Every default-on key reaches an installed service, so its `0` kill switch
/// does; the forwarded opt-ins reach it too, so an operator can set them.
@Suite("SDK speed switches")
struct SDKOptInSpeedSwitchesTests {
    static let onKeys = ["DARKBLOOM_CBV2_TOPK_FIRST", "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE"]

    static let qwen4PlainForwardedOptIns = [
        "DARKBLOOM_QWEN4_MULTIROW_MOE_FRONT_BAND",
        "DARKBLOOM_QWEN4_PLAIN_SINGLE_CB",
        "DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE",
        "DARKBLOOM_QWEN4_QSA_POOLED_OVERLAY",
        "DARKBLOOM_QWEN4_QSA_GQA8_DEPAD",
        "DARKBLOOM_QWEN4_QSA_POOLED_INPLACE",
        "DARKBLOOM_QWEN4_QSA_SELECT_REFRESH",
        "DARKBLOOM_QWEN4_QSA_GATE_FUSED",
        "DARKBLOOM_QWEN4_PLAIN_LONGCTX_STACK",
        "DARKBLOOM_QWEN4_QSA_WIDE_BN",
        "DARKBLOOM_QWEN4_QSA_TOPK_PARTITIONS",
        "DARKBLOOM_QWEN4_MTP_DEPTH_POLICY",
    ]

    static let cbv2PolicyForwardedOptIns = [
        "DARKBLOOM_CBV2_DEADLINE_RETIRED_INFLIGHT",
        "DARKBLOOM_CBV2_DECODE_PRIORITY",
        "DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS",
        "DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET",
        "DARKBLOOM_CBV2_DECODE_FIXED_COST",
        "DARKBLOOM_CBV2_DECODE_ROW_COST",
        "DARKBLOOM_CBV2_PREFILL_TOKEN_COST",
        "DARKBLOOM_QWEN4_PREFILL_SLICE_LAYERS",
        "DARKBLOOM_QWEN4_PREFILL_SLICE_PENDING_ROWS",
    ]

    @Test func everySwitchReachesTheInstalledService() {
        let forwardedOptIns = [
            "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS",
            "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID",
            "DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET",
            "DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP",
            "DARKBLOOM_QWEN4_HEAD_TILE_ROWS6",
        ] + Self.qwen4PlainForwardedOptIns + Self.cbv2PolicyForwardedOptIns
        for key in Self.onKeys + forwardedOptIns {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"], injected: [])[key] == "0", "\(key)")
        }
    }

    @Test func theMeasuredSwitchesAreOnByDefault() {
        for key in Self.onKeys {
            #expect(SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.injectableKeys.contains(key), "\(key)")
            // Unset or empty: the release's default, the SDK's on word.
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == "1", "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [key: ""]).set[key] == "1", "\(key)")
            // The operator's value wins: `0` is the kill switch.
            #expect(SDKFeatureDefaults.plan(environment: [key: "0"]).set[key] == nil, "\(key)")
            // The release's value is never written into a service plist.
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [key])[key] == nil, "\(key)")
        }
    }

    @Test func everyDefaultOnKeyIsForwarded() {
        for key in SDKFeatureDefaults.onByDefault {
            #expect(LaunchAgent.passthroughEnvKeys.contains(key), "\(key)")
        }
    }

    @Test func theUnmeasuredOrSlowerSwitchesStayOff() {
        let offKeys = [
            "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS", "DARKBLOOM_INKLING2_DSPARK_PIPELINED",
            "DARKBLOOM_INKLING2_DSPARK_COMPILED_CHAIN", "DARKBLOOM_INKLING2_DSPARK_CERTIFIED",
            "DARKBLOOM_INKLING_MTP_COUPLED", "DARKBLOOM_GEMMA4_MTP_COUPLED", "DARKBLOOM_GEMMA4_CB_OPS",
            "DARKBLOOM_INKLING2_MTP_CB_OPS",
            "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID",
            "DARKBLOOM_QWEN4_MTP_COHORT_ROW_BUDGET",
            "DARKBLOOM_CBV2_MULTI_DECODE_HOLD_CAP",
            "DARKBLOOM_QWEN4_HEAD_TILE_ROWS6",
        ] + Self.qwen4PlainForwardedOptIns + Self.cbv2PolicyForwardedOptIns
        for key in offKeys {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
        }
    }
}
