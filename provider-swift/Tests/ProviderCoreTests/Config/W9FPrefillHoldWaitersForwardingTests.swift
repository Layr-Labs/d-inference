// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// The W9F waiter-aware prefill hold switch is an opt-in integer: any
/// non-empty value reaches the installed service and a near name does not.
@Suite("W9F prefill hold waiters switch forwarding")
struct W9FPrefillHoldWaitersForwardingTests {
    static let key = "DARKBLOOM_CBV2_PREFILL_HOLD_WAITERS"

    static func forwarded(_ key: String, _ value: String) -> String? {
        LaunchAgent.passthroughEnvironment(
            from: [key: value], injected: [], qwen4ResidencyProjected: false)[key]
    }

    @Test func switchIsForwardedAtAnyNonEmptyValue() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.key))
        for value in ["0", "1", "2", "64", "on", "bogus"] {
            #expect(Self.forwarded(Self.key, value) == value, "\(value)")
        }
        #expect(Self.forwarded(Self.key, "") == nil)
    }

    @Test func nearNamesAreNotForwarded() {
        for unlisted in [
            "DARKBLOOM_CBV2_PREFILL_HOLD_WAITER",
            "DARKBLOOM_CBV2_PREFILL_HOLD_WAITERS2",
            "DARKBLOOM_CBV2_PREFILL_HOLD_WAITERS_MIN",
            "darkbloom_cbv2_prefill_hold_waiters",
        ] {
            #expect(!LaunchAgent.inferencePassthroughEnvKeys.contains(unlisted), "\(unlisted)")
            #expect(Self.forwarded(unlisted, "1") == nil, "\(unlisted)")
        }
    }
}
