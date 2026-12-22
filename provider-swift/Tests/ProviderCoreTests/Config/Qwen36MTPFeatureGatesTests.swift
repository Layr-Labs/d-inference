// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Per-build MTP opt-in gates for `qwen3.6-35b-a3b-vl-mtp-mxfp8`
/// (`SDKFeatureDefaults.qwen36StopStringMTPKey`,
/// `qwen36ConstraintSpansKey`, `qwen36GrammarMTPKey`).
///
/// All three default OFF pending real-weight M5 GPU parity/throughput
/// qualification, apply only to the exact catalog build, preserve existing
/// global kill-switch precedence (`DARKBLOOM_MTP_STOP_STRING_ROWS=0`,
/// `DARKBLOOM_CONSTRAINT_SPANS=0`, `DARKBLOOM_CBV2_MTP_GRAMMAR=0`), and keep
/// grammar MTP gated on constraint spans.
@Suite("Qwen 3.6 MTP feature opt-in gates")
struct Qwen36MTPFeatureGatesTests {
    static let qwen36 = SDKFeatureDefaults.qwen36CatalogModelID
    static let stopKey = SDKFeatureDefaults.qwen36StopStringMTPKey
    static let spansKey = SDKFeatureDefaults.qwen36ConstraintSpansKey
    static let grammarKey = SDKFeatureDefaults.qwen36GrammarMTPKey

    private func apply(
        modelId: String = Self.qwen36,
        modelType: String? = "qwen3_5_moe",
        environment: [String: String] = [:],
        processEnvironment: [String: String] = [:],
        initialSpans: Bool = false,
        initialGrammar: Bool = false
    ) -> (config: CBv2MTPConfig, on: [String]) {
        var config = CBv2MTPConfig(
            enabled: true,
            constrainedSpeculation: initialGrammar,
            freeSpanSpeculation: initialSpans)
        let on = SDKFeatureDefaults.applyMTPDefaults(
            to: &config, modelId: modelId, environment: environment,
            processEnvironment: processEnvironment, modelType: modelType)
        return (config, on)
    }

    @Test("all three Qwen 3.6 gates default OFF while penalty rows stay ON")
    func defaultsStayOffPendingQualification() {
        let result = apply()
        #expect(!result.config.stopStringSpeculation)
        #expect(!result.config.freeSpanSpeculation)
        #expect(!result.config.constrainedSpeculation)
        #expect(result.config.penaltySpeculation)
        #expect(result.config.repetitionPenaltySpeculation)
        #expect(!result.on.contains(MTPStopStringRows.environmentKey))
        #expect(!result.on.contains(SDKFeatureDefaults.constraintSpansKey))
        #expect(!result.on.contains(SDKFeatureDefaults.grammarMTPKey))
        #expect(!SDKFeatureDefaults.onByDefault.contains(Self.stopKey))
        #expect(!SDKFeatureDefaults.onByDefault.contains(Self.spansKey))
        #expect(!SDKFeatureDefaults.onByDefault.contains(Self.grammarKey))
    }

    @Test("stop-string MTP opt-in activates only for exact Qwen 3.6 catalog build")
    func stopStringOptInExactBuildOnly() {
        for word in ["1", "true", "YES", " on ", "TrUe"] {
            let slotOn = apply(environment: [Self.stopKey: word])
            #expect(slotOn.config.stopStringSpeculation, "slot=\(word)")
            #expect(!slotOn.config.freeSpanSpeculation)
            #expect(!slotOn.config.constrainedSpeculation)
            #expect(slotOn.on.contains(MTPStopStringRows.environmentKey) == CBv2MTPConfig.envStopStringSpeculation)

            let processOn = apply(processEnvironment: [Self.stopKey: word])
            #expect(processOn.config.stopStringSpeculation, "process=\(word)")
        }

        for word in ["0", "false", "no", "off", " OFF ", "", "2", "junk"] {
            let off = apply(environment: [Self.stopKey: word])
            #expect(!off.config.stopStringSpeculation, "off=\(word)")
        }

        // Slot-level off overrides process-level opt-in.
        let overridden = apply(
            environment: [Self.stopKey: "0"],
            processEnvironment: [Self.stopKey: "1"])
        #expect(!overridden.config.stopStringSpeculation)

        // Never leaks to sibling builds, wrong case, or other families.
        for other in [
            "QWEN3.6-35B-A3B-VL-MTP-MXFP8",
            "qwen3.6-35b-a3b-vl-mtp-mxfp8-other",
            "qwen3.6-35b-a3b",
            "qwen3.5-35b-a3b",
            "Qwen3.5-9B",
            "EigenLabs/Qwen3.8-27B-4bit-mtp",
            "glm-5.3-flash",
            "nvidia-nemotron-3.5-super",
        ] {
            let res = apply(modelId: other, environment: [Self.stopKey: "1"])
            #expect(!res.config.stopStringSpeculation, "\(other)")
        }
    }

    @Test("constraint spans and grammar MTP opt-ins respect build scope, span dependency, and global kill switches")
    func constraintSpansAndGrammarOptIns() {
        // Spans alone activates freeSpanSpeculation without turning grammar on.
        let spansOnly = apply(environment: [Self.spansKey: "1"])
        #expect(spansOnly.config.freeSpanSpeculation)
        #expect(!spansOnly.config.constrainedSpeculation)
        #expect(spansOnly.on.contains(SDKFeatureDefaults.constraintSpansKey))
        #expect(!spansOnly.on.contains(SDKFeatureDefaults.grammarMTPKey))

        // Grammar alone without spans stays OFF (matches measured spans+grammar invariant).
        let grammarAlone = apply(environment: [Self.grammarKey: "1"])
        #expect(!grammarAlone.config.freeSpanSpeculation)
        #expect(!grammarAlone.config.constrainedSpeculation)

        // Spans + grammar activates both.
        let both = apply(environment: [Self.spansKey: "1", Self.grammarKey: "1"])
        #expect(both.config.freeSpanSpeculation)
        #expect(both.config.constrainedSpeculation)
        #expect(both.on.contains(SDKFeatureDefaults.constraintSpansKey))
        #expect(both.on.contains(SDKFeatureDefaults.grammarMTPKey))

        // Operator global spans=1 plus Qwen3.6 grammar opt-in activates grammar.
        let operatorSpansPlusGrammar = apply(
            environment: [SDKFeatureDefaults.constraintSpansKey: "1", Self.grammarKey: "1"],
            initialSpans: true)
        #expect(operatorSpansPlusGrammar.config.freeSpanSpeculation)
        #expect(operatorSpansPlusGrammar.config.constrainedSpeculation)
        #expect(operatorSpansPlusGrammar.on.contains(SDKFeatureDefaults.grammarMTPKey))

        // Global kill switches ALWAYS win over Qwen 3.6 opt-ins (slot or process env).
        let spansKilled = apply(
            environment: [
                Self.spansKey: "1",
                Self.grammarKey: "1",
                SDKFeatureDefaults.constraintSpansKey: "0",
            ])
        #expect(!spansKilled.config.freeSpanSpeculation)
        #expect(!spansKilled.config.constrainedSpeculation)

        let spansKilledInProcess = apply(
            environment: [Self.spansKey: "1", Self.grammarKey: "1"],
            processEnvironment: [SDKFeatureDefaults.constraintSpansKey: "0"])
        #expect(!spansKilledInProcess.config.freeSpanSpeculation)
        #expect(!spansKilledInProcess.config.constrainedSpeculation)

        let grammarKilled = apply(
            environment: [
                Self.spansKey: "1",
                Self.grammarKey: "1",
                SDKFeatureDefaults.grammarMTPKey: "0",
            ])
        #expect(grammarKilled.config.freeSpanSpeculation)
        #expect(!grammarKilled.config.constrainedSpeculation)
        #expect(grammarKilled.on.contains(SDKFeatureDefaults.constraintSpansKey))
        #expect(!grammarKilled.on.contains(SDKFeatureDefaults.grammarMTPKey))

        // Never leaks to other models.
        for other in [
            "qwen3.5-35b-a3b", "Qwen3.5-9B", "gemma-4-26b-qat-4bit",
            "mlx-community/Qwen3.6-35B-A3B-4bit", "QWEN3.6-35B-A3B-VL-MTP-MXFP8",
        ] {
            let res = apply(
                modelId: other,
                environment: [Self.spansKey: "1", Self.grammarKey: "1"])
            #expect(!res.config.freeSpanSpeculation, "\(other) spans")
            #expect(!res.config.constrainedSpeculation, "\(other) grammar")
        }
    }

    @Test("slot log line reports activated Qwen 3.6 switches and LaunchAgent forwards all three opt-in keys")
    func slotLineAndLaunchAgentPassthrough() {
        let allOn = apply(environment: [
            Self.stopKey: "1",
            Self.spansKey: "1",
            Self.grammarKey: "1",
        ])
        let line = SDKFeatureDefaults.slotLine(
            modelId: Self.qwen36, modelType: "qwen3_5_moe", on: allOn.on)
        #expect(line.contains(SDKFeatureDefaults.constraintSpansKey))
        #expect(line.contains(SDKFeatureDefaults.grammarMTPKey))
        if CBv2MTPConfig.envStopStringSpeculation {
            #expect(line.contains(MTPStopStringRows.environmentKey))
        }
        #expect(line.hasSuffix("(model type qwen3_5_moe)"))

        for key in [Self.stopKey, Self.spansKey, Self.grammarKey] {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(!WatchdogAgent.passthroughEnvKeys.contains(key), "\(key)")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
            #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
        }
    }
}
