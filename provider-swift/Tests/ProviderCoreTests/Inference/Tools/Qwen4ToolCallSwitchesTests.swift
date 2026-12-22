// Copyright © 2026 Eigen Labs.

import Foundation
import Testing

@testable import ProviderCore

/// The three Qwen4 tool-call switches reach an installed service as reviewed: the auto-call
/// check and its retry as Qwen4 kill switches carried only at their off word,
/// the reasoning hold as an opt-in carried at any value. Only string literals
/// and the provider's own entry points: in the code before this change every assertion here FAILS (RED).
@Suite("Qwen4 tool-call switches reach the launchd job")
struct Qwen4ToolCallSwitchesTests {
    static let hold = "DARKBLOOM_TOOL_REASONING_HOLD_QWEN4"

    @Test(arguments: ["DARKBLOOM_QWEN4_AUTO_CALL_CHECK", "DARKBLOOM_QWEN4_AUTO_CALL_RETRY"])
    func theCheckAndRetryKeysAreReviewedQwen4KillSwitchesForwardedOnlyAtTheirOffWord(key: String) {
        #expect(Qwen4KillSwitches.byKey[key]?.restore == .offWord)
        #expect(Qwen4KillSwitches.byKey[key]?.changesCapacity == false)
        #expect(Qwen4KillSwitches.keepsServingProfile(key: key, value: "0"))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == nil)
    }

    @Test func theHoldKeyIsAnOptInThatReachesTheLaunchdJob() {
        #expect(LaunchAgent.passthroughEnvironment(from: [Self.hold: "1"])[Self.hold] == "1")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.hold))
        #expect(Qwen4KillSwitches.byKey[Self.hold] == nil)
        #expect(!Self.hold.hasPrefix("DARKBLOOM_QWEN4_"))
    }
}
