import Foundation
import Testing

import MLXLMCommon
@testable import ProviderCore

@Suite("Qwen4 fair-share decode policy wiring")
struct FairShareDecodePolicyWiringTests {
    static let ultra: (family: ChipFamily, tier: ChipTier) = (.m5, .ultra)
    static let max: (family: ChipFamily, tier: ChipTier) = (.m5, .max)

    static func policy(
        _ modelType: String?, _ chip: (family: ChipFamily, tier: ChipTier)?,
        _ environment: [String: String]
    ) -> CBv2FairShareDecodePolicy? {
        EngineV2Factory.fairShareDecodePolicy(
            modelType: modelType, chipIdentity: chip, environment: environment)
    }

    @Test func installedServicesPreserveTheReleaseMixedPrefillPolicy() {
        let direct = Set(CBv2FairShareDecodePolicy.allKeys)
        #expect(direct.count == 11)
        #expect(direct.isSubset(of: LaunchAgentForwardingRegistry.entries.map(\.key)))
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.test.direct", programArguments: ["/bin/true", "start", "--foreground"],
            logPath: "/tmp/direct-test.log", environment: Self.on)
        let installed = plist["EnvironmentVariables"] as? [String: String] ?? [:]
        #expect(installed == Self.on)
        #expect(Self.policy("qwen4_moe", Self.ultra, installed) != nil)
        for key in CBv2FairShareDecodePolicy.allKeys {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
            let value = key == CBv2FairShareDecodePolicy.targetRoundUsKey ? "1000" : "1"
            #expect(LaunchAgent.passthroughEnvironment(from: [key: value], injected: [])[key] == value)
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "-1"], injected: [])[key] == nil)
        }
        let layer = EngineV2Factory.fairShareLayerKey
        for value in ["0", "2"] {
            #expect(LaunchAgent.passthroughEnvironment(from: [layer: value], injected: [])[layer] == value)
        }
        for raw in ["999", "1000001", "bad", ""] {
            var bad = Self.on
            bad[CBv2FairShareDecodePolicy.targetRoundUsKey] = raw
            #expect(LaunchAgent.passthroughEnvironment(from: bad, injected: [])[layer] == nil)
        }
    }

    @Test func tailProbesAndTracesStayDirectOnly() {
        let keys = [
            EngineV2Factory.fairTailTrioKey, EngineV2Factory.fairTailProgressKey,
            "DARKBLOOM_QWEN4_FAIR_TAIL_PAID", "DARKBLOOM_QWEN4_FAIR_TAIL_PROBE",
        ]
        #expect(EngineV2Factory.fairTailTrioKey == "DARKBLOOM_QWEN4_FAIR_TAIL_TRIO")
        #expect(EngineV2Factory.fairTailProgressKey == "DARKBLOOM_QWEN4_FAIR_TAIL_PROGRESS")
        let direct = Set(Array(keys.dropFirst(2)) + keys.map { $0 + "_TRACE" })
        #expect(direct.isDisjoint(with: LaunchAgentForwardingRegistry.entries.map(\.key)))
        for raw in ["1", "0", "", "true", " 1"] {
            var environment = Self.on
            for key in direct { environment[key] = raw }
            let forwarded = LaunchAgent.passthroughEnvironment(from: environment, injected: [])
            #expect(direct.isDisjoint(with: forwarded.keys))
            let plist = LaunchAgent.makeServicePlist(
                label: "io.darkbloom.test.tail", programArguments: ["/bin/true", "start", "--foreground"],
                logPath: "/tmp/tail-test.log", environment: environment)
            let installed = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            #expect(direct.isDisjoint(with: installed.keys))
            #expect(installed[EngineV2Factory.fairShareLayerKey] == "1")
        }
    }

    static let on = [
        CBv2FairShareDecodePolicy.switchKey: "1",
        CBv2FairShareDecodePolicy.targetRoundUsKey: "7240",
        CBv2FairShareDecodePolicy.maxStallRoundsKey: "4",
        EngineV2Factory.fairShareLayerKey: "1",
    ]

    @Test func schedulerAndDeadlineUseTheSameExplicitPolicy() {
        let environment = [
            EngineV2Factory.maxPartialPrefillsKey: "1",
            "DARKBLOOM_CBV2_DECODE_PRIORITY": "on",
            "DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS": "3",
            "DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET": "900",
            "DARKBLOOM_CBV2_DECODE_FIXED_COST": "47",
            "DARKBLOOM_CBV2_DECODE_ROW_COST": "17",
            "DARKBLOOM_CBV2_PREFILL_TOKEN_COST": "2",
        ]
        let config = EngineV2Factory.productionSchedulerConfig(
            maxConcurrentRequests: 3, chipIdentity: nil, environment: environment)
        #expect(config.decodePriorityEnabled)
        #expect(config.prefillDecodeMaxRows == 3)
        #expect(config.prefillDecodeBudget == 900)
        #expect(config.decodeFixedCost == 47)
        #expect(config.decodeRowCost == 17)
        #expect(config.prefillTokenCost == 2)
        #expect(!EngineV2Factory.prefillDeadlineProjectionSupported(environment: environment))

        var off = environment
        off["DARKBLOOM_CBV2_DECODE_PRIORITY"] = "off"
        off["DARKBLOOM_CBV2_PREFILL_DECODE_MAX_ROWS"] = "0"
        off["DARKBLOOM_CBV2_PREFILL_DECODE_BUDGET"] = "invalid"
        let restored = EngineV2Factory.productionSchedulerConfig(
            maxConcurrentRequests: 3, chipIdentity: nil, environment: off)
        #expect(!restored.decodePriorityEnabled)
        #expect(restored.prefillDecodeMaxRows == nil)
        #expect(restored.prefillDecodeBudget == nil)
        #expect(restored.decodeFixedCost == 41)
        #expect(restored.decodeRowCost == 16)
        #expect(restored.prefillTokenCost == 1)
        #expect(EngineV2Factory.prefillDeadlineProjectionSupported(environment: off))
    }

    @Test func requiresAllActivationInputs() {
        let type = "qwen4_moe"
        #expect(Self.policy(type, Self.ultra, [:]) == nil)
        for key in [CBv2FairShareDecodePolicy.switchKey,
            CBv2FairShareDecodePolicy.targetRoundUsKey, EngineV2Factory.fairShareLayerKey]
        {
            var env = Self.on
            for value in [nil, "0", "invalid"] as [String?] {
                env[key] = value
                #expect(Self.policy(type, Self.ultra, env) == nil)
            }
        }
        for key in [CBv2FairShareDecodePolicy.minTokensKey,
            CBv2FairShareDecodePolicy.assumedDepthKey, EngineV2Factory.fairShareLayerKey]
        {
            var env = Self.on
            env[key] = "2"
            #expect(Self.policy(type, Self.ultra, env) == nil)
        }
    }

    @Test func scopedToM5A3BFamilies() {
        for model in ["qwen4_moe", "qwen4_moe_text", " QWEN4_MOE_TEXT "] {
            #expect(Self.policy(model, Self.ultra, Self.on)?.targetRoundUs == 7240)
            #expect(Self.policy(model, Self.max, Self.on)?.maxStallRounds == 4)
            #expect(Self.policy(model, nil, Self.on) == nil)
            #expect(Self.policy(model, (.m5, .pro), Self.on) == nil)
            #expect(Self.policy(model, (.m3, .ultra), Self.on) == nil)
        }
        for model in [nil, "", "qwen4_exp", "qwen4_exp_text", "gemma4_text"] as [String?] {
            #expect(Self.policy(model, Self.ultra, Self.on) == nil)
        }
        let config = EngineV2Factory.productionSchedulerConfig(
            maxConcurrentRequests: 3, model: nil, chipIdentity: Self.ultra, environment: Self.on)
        #expect(config.fairShareDecodePolicy == nil)
    }
}
