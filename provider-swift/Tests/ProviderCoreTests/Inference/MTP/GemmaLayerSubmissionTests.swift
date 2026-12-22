import Foundation
@testable import MLXLMCommon
@testable import ProviderCore
import Testing

/// `DARKBLOOM_GEMMA_LAYER_SUBMIT`: the Gemma 4 26B QAT engine's own layer
/// submission stride, on M5 Ultra, Max and Pro, never another model's.
@Suite("Gemma layer submission")
struct GemmaLayerSubmissionTests {
    static let gemma = "gemma-4-26b-qat-4bit"
    static let ultra = "Apple M5 Ultra"
    static let key = GemmaLayerSubmission.environmentKey
    static let sdkKey = GemmaLayerSubmission.sdkEnvironmentKey

    static func stride(_ environment: [String: String], model: String = gemma, chip: String = ultra,
                       onByDefault: Bool = false) -> Int? {
        GemmaLayerSubmission.decide(modelID: model, chipName: chip, environment: environment,
                                    onByDefault: onByDefault).stride
    }

    @Test func offByDefaultInThisRelease() {
        #expect(GemmaLayerSubmission.onByDefault == false)
        #expect(Self.stride([:]) == nil)
        #expect(Self.stride([Self.key: ""]) == nil)
    }

    @Test func anOnWordSetsTheSameStrideAsTheSDKKeyDoes() {
        for word in ["1", "on", "true", "yes", " ON "] {
            #expect(Self.stride([Self.key: word]) == 1, "\(word)")
        }
        // The value `DARKBLOOM_CBV2_LAYER_SUBMIT=1` gives every engine.
        #expect(GemmaLayerSubmission.measuredStride == CBv2LayerSubmission.stride("1"))
    }

    @Test func theDefaultTurnsItOnWhenAReleaseFlipsIt() {
        #expect(Self.stride([:], onByDefault: true) == 1)
        #expect(Self.stride([Self.key: "0"], onByDefault: true) == nil)
    }

    @Test func zeroAndOffWordsAreTheKillSwitch() {
        for word in ["0", "off", "false", "no", " Off "] {
            #expect(Self.stride([Self.key: word], onByDefault: true) == nil, "\(word)")
        }
    }

    @Test func maxAndProRequireOptIn() {
        for chip in ["Apple M5 Max", "Apple M5 Pro"] {
            #expect(Self.stride([:], chip: chip) == nil)
            #expect(Self.stride([Self.key: "1"], chip: chip) == 1)
        }
        for chip in ["Apple M5", "Apple M3 Ultra", "Apple M4 Max", "Unknown"] {
            #expect(Self.stride([Self.key: "1"], chip: chip, onByDefault: true) == nil, "\(chip)")
        }
    }

    @Test func onlyTheGemmaQATBuild() {
        for model in ["thinkingmachines/Inkling-2-Mini", "qwen3.6-35b-a3b-vl-mtp-mxfp8",
                      "EigenLabs/Qwen3.8-27B-4bit-mtp", "gpt-oss-20b", "gemma-4-26b", "gemma-4-26b-8bit"] {
            #expect(Self.stride([Self.key: "1"], model: model, onByDefault: true) == nil, "\(model)")
        }
    }

    @Test func anOperatorsSDKKeyWins() {
        for value in ["0", "1", "4", "off"] {
            let decision = GemmaLayerSubmission.decide(
                modelID: Self.gemma, chipName: Self.ultra, environment: [Self.key: "1", Self.sdkKey: value],
                onByDefault: true)
            #expect(decision.stride == nil, "\(value)")
            #expect(decision.reason.contains(Self.sdkKey))
        }
    }

    /// One process, two engines: Gemma's loop configuration gets the stride,
    /// a co-resident Inkling 2 or Qwen engine keeps the SDK default (nil, so
    /// the unset environment key: off), and prompt steps stay the SDK's.
    @Test func aCoResidentEngineKeepsTheSDKDefault() {
        let environment = [Self.key: "1"]
        var gemma = CBv2EngineLoopConfig()
        GemmaLayerSubmission.apply(Self.stride(environment), to: &gemma)
        #expect(gemma.layerSubmissionStride == 1)
        #expect(gemma.layerSubmissionIncludesPrefill == nil)
        for other in ["thinkingmachines/Inkling-2-Mini", "qwen3.6-35b-a3b-vl-mtp-mxfp8"] {
            var config = CBv2EngineLoopConfig()
            GemmaLayerSubmission.apply(Self.stride(environment, model: other), to: &config)
            #expect(config.layerSubmissionStride == nil, "\(other)")
            #expect(config.layerSubmissionIncludesPrefill == nil, "\(other)")
        }
        #expect(ProcessInfo.processInfo.environment[Self.sdkKey] == nil)
    }

    /// The three keys reach the installed service; the provider never sets
    /// the SDK's process-wide key itself.
    @Test func theKeysReachTheServiceAndTheSDKKeyIsNeverADefault() {
        for key in [Self.key, Self.sdkKey, "DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL"] {
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key), "\(key)")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [])[key] == "1", "\(key)")
        }
        for key in [Self.sdkKey, "DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL"] {
            #expect(!SDKFeatureDefaults.onByDefault.contains(key), "\(key)")
            #expect(SDKFeatureDefaults.plan(environment: [:]).set[key] == nil, "\(key)")
        }
    }

    @Test func theStartupLineNamesTheStride() {
        let on = GemmaLayerSubmission.decide(modelID: Self.gemma, chipName: Self.ultra, environment: [:], onByDefault: true)
        #expect(GemmaLayerSubmission.startupLine(modelID: Self.gemma, on)
            == "engine_v2: gemma-4-26b-qat-4bit layer submission stride 1 (DARKBLOOM_GEMMA_LAYER_SUBMIT default)")
        // The two lines the serve check greps for (=1 on a build whose default is off; Inkling beside it).
        let on1 = GemmaLayerSubmission.decide(modelID: Self.gemma, chipName: Self.ultra, environment: [Self.key: "1"])
        #expect(GemmaLayerSubmission.startupLine(modelID: Self.gemma, on1)
            == "engine_v2: gemma-4-26b-qat-4bit layer submission stride 1 (DARKBLOOM_GEMMA_LAYER_SUBMIT on)")
        let inkling = "thinkingmachines/Inkling-2-Mini"
        let ink = GemmaLayerSubmission.decide(modelID: inkling, chipName: Self.ultra, environment: [Self.key: "1"])
        #expect(GemmaLayerSubmission.startupLine(modelID: inkling, ink)
            == "engine_v2: thinkingmachines/Inkling-2-Mini layer submission stride sdk-default (not the Gemma 4 26B QAT build)")
        let killed = GemmaLayerSubmission.decide(modelID: Self.gemma, chipName: Self.ultra, environment: [Self.key: "0"])
        #expect(GemmaLayerSubmission.startupLine(modelID: Self.gemma, killed)
            == "engine_v2: gemma-4-26b-qat-4bit layer submission stride sdk-default (DARKBLOOM_GEMMA_LAYER_SUBMIT=0)")
        let qwen = GemmaLayerSubmission.decide(modelID: "qwen3.6-35b-a3b-vl-mtp-mxfp8", chipName: Self.ultra, environment: [:])
        #expect(GemmaLayerSubmission.startupLine(modelID: "qwen3.6-35b-a3b-vl-mtp-mxfp8", qwen)
            == "engine_v2: qwen3.6-35b-a3b-vl-mtp-mxfp8 layer submission stride sdk-default (not the Gemma 4 26B QAT build)")
    }
}
