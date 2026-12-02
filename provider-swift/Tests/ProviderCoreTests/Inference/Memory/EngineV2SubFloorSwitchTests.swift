// Copyright © 2026 Eigen Labs.

import Testing

@testable import ProviderCore

/// The sub-floor rule's off switch (`EngineV2Bridge.subFloorRefusalKey`): on by
/// default, an EngineV2 slot below the minimum KV grant advertises width 0 and
/// refuses new requests; switched off, it keeps its width and serves, as in
/// 0.10.19. Both the heartbeat and the service allowance read the one predicate.
@Suite("EngineV2 sub-floor rule: off switch")
struct EngineV2SubFloorSwitchTests {
    @Test func theSwitchIsOnUnlessSetOff() {
        #expect(EngineV2Bridge.subFloorRefusalKey == "DARKBLOOM_SUB_FLOOR_REFUSAL")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(EngineV2Bridge.subFloorRefusalKey))
        #expect(EngineV2Bridge.isSubFloorRefusalEnabled(nil))
        for raw in ["1", "on", "yes", "2", ""] { #expect(EngineV2Bridge.isSubFloorRefusalEnabled(raw), "\(raw)") }
        for raw in ["0", " OFF ", "false", "No"] { #expect(!EngineV2Bridge.isSubFloorRefusalEnabled(raw), "\(raw)") }
    }

    @Test func switchedOffASubFloorSlotKeepsItsWidth() {
        let floor = Int(UnifiedMemoryCap.minimumLoadKVBytes)
        // On (the default): below the floor counts, at the floor does not.
        #expect(EngineV2Bridge.isBelowMinimumKV(grant: floor - 1, isEngineV2: true, enabled: true))
        #expect(!EngineV2Bridge.isBelowMinimumKV(grant: floor, isEngineV2: true, enabled: true))
        // Off: nothing is below the floor, so width and admission are as before.
        #expect(!EngineV2Bridge.isBelowMinimumKV(grant: floor - 1, isEngineV2: true, enabled: false))
        // Never: an unset grant, or a slot that isn't EngineV2.
        #expect(!EngineV2Bridge.isBelowMinimumKV(grant: nil, isEngineV2: true, enabled: true))
        #expect(!EngineV2Bridge.isBelowMinimumKV(grant: floor - 1, isEngineV2: false, enabled: true))
    }
}
