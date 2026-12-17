// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// `DARKBLOOM_GEMMA4_NATIVE_ENCODER`: Gemma 4's native zero-Jinja chat encoder
/// is opt-in (`off` default, `shadow` compares off-path while swift-jinja
/// serves, `on` serves it with fallback). Every mode keeps the shared
/// prompt-contract renderer for `gemma4`/`gemma4_text`: the native render is
/// byte-identical to the served template, so the environment never claims a
/// separate renderer identity.
@Suite("Gemma4 native chat encoder flag")
struct Gemma4NativeChatEncodingFlagTests {
    private static let key = PromptContractIdentity.gemma4NativeEncoderEnvironmentKey
    private static let verifyKey = Gemma4NativeChatEncoding.verifyEnvironmentKey

    @Test func switchIsOffByDefaultAndTriState() {
        let key = Self.key
        #expect(key == "DARKBLOOM_GEMMA4_NATIVE_ENCODER")
        #expect(Self.verifyKey == "DARKBLOOM_GEMMA4_NATIVE_ENCODER_VERIFY")
        #expect(PromptContractIdentity.gemma4NativeEncoderMode(environment: [:]) == .off)
        #expect(PromptContractIdentity.gemma4NativeEncoderMode(environment: [key: "shadow"]) == .shadow)
        #expect(PromptContractIdentity.gemma4NativeEncoderMode(environment: [key: " SHADOW "]) == .shadow)
        for on in ["on", "ON", "1", "true", "TRUE", "yes", " on\n"] {
            #expect(PromptContractIdentity.gemma4NativeEncoderMode(environment: [key: on]) == .on, "\(on)")
        }
        for off in ["", " ", "0", "false", "NO", " off ", "2", "enabled", "y"] {
            #expect(PromptContractIdentity.gemma4NativeEncoderMode(environment: [key: off]) == .off, "\(off)")
        }
        #expect(!PromptContractIdentity.gemma4NativeChatEncoderEnabled(environment: [:]))
        #expect(!PromptContractIdentity.gemma4NativeChatEncoderEnabled(environment: [key: "shadow"]))
        #expect(PromptContractIdentity.gemma4NativeChatEncoderEnabled(environment: [key: "on"]))
        #expect(Gemma4NativeChatEncoding.mode(environment: [key: "shadow"]) == .shadow)
        #expect(Gemma4NativeChatEncoding.enabled(environment: [key: "shadow"]) == false)
        #expect(Gemma4NativeChatEncoding.enabled(environment: [key: "on"]))
        #expect(Gemma4NativeChatEncoding.applies(modelType: "gemma4", enabled: true))
        #expect(Gemma4NativeChatEncoding.applies(modelType: "gemma4_text", enabled: true))
        #expect(!Gemma4NativeChatEncoding.applies(modelType: "gemma4_vision", enabled: true))
        #expect(!Gemma4NativeChatEncoding.applies(modelType: "diffusion_gemma", enabled: true))
        #expect(!Gemma4NativeChatEncoding.applies(modelType: "qwen4_moe", enabled: true))
        #expect(!Gemma4NativeChatEncoding.applies(modelType: "gemma4", enabled: false))
    }

    @Test func verificationIntervalDefaultsAndOverrides() {
        #expect(Gemma4NativeChatEncoding.verificationInterval(environment: [:]) == 256)
        #expect(Gemma4NativeChatEncoding.verificationInterval(environment: [Self.verifyKey: "0"]) == 0)
        #expect(Gemma4NativeChatEncoding.verificationInterval(environment: [Self.verifyKey: " 32 "]) == 32)
        #expect(Gemma4NativeChatEncoding.verificationInterval(environment: [Self.verifyKey: "-1"]) == 256)
        #expect(Gemma4NativeChatEncoding.verificationInterval(environment: [Self.verifyKey: "fast"]) == 256)
    }

    @Test func rendererIdentityStaysSharedForGemma4() {
        // The native encoder renders the served template byte for byte and
        // emits the same token IDs, so the prompt contract must not claim a
        // distinct renderer from the environment alone (nor when a tokenizer
        // self-check could have disabled native serving); it stays the shared
        // template renderer in every mode.
        for type in ["gemma4", "gemma4_text"] {
            for environment in [
                [String: String](), [Self.key: "off"], [Self.key: "shadow"],
                [Self.key: "on"], [Self.key: "1"], [Self.key: "true"],
            ] {
                #expect(PromptContractIdentity.renderer(modelType: type, environment: environment)
                    == PromptContractIdentity.rendererVersion, "\(type)")
            }
        }
        for type in ["gemma4_vision", "diffusion_gemma", "qwen3_5"] {
            for environment in [[:], [Self.key: "on"], [Self.key: "0"]] {
                #expect(PromptContractIdentity.renderer(modelType: type, environment: environment)
                    == PromptContractIdentity.rendererVersion, "\(type)")
            }
        }
        #expect(PromptContractIdentity.rendererVersion == "swift-jinja-request-date-compatible-v4")
        #expect(PromptContractIdentity.qwen4NativeEncoderEnabled(environment: [:]))
        #expect(PromptContractIdentity.renderer(modelType: "qwen4_moe", environment: [:])
            == PromptContractIdentity.qwen4NativeEncoderRenderer)
    }

    @Test func fastRenderSwitchIsOffByDefaultAndOptIn() {
        let fastKey = Gemma4NativeChatEncoding.fastRenderEnvironmentKey
        #expect(fastKey == "DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER")
        #expect(!Gemma4NativeChatEncoding.fastRenderEnabled(environment: [:]))
        for on in ["1", "true", "TRUE", "yes", "on", " ON ", "\ton\n"] {
            #expect(Gemma4NativeChatEncoding.fastRenderEnabled(environment: [fastKey: on]), "\(on)")
        }
        for off in ["", " ", "0", "false", "NO", " off ", "2", "enabled", "y"] {
            #expect(!Gemma4NativeChatEncoding.fastRenderEnabled(environment: [fastKey: off]), "\(off)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(fastKey))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(fastKey))
        for value in ["0", "false", "off", "on", "unexpected", " 0 "] {
            #expect(LaunchAgent.passthroughEnvironment(from: [fastKey: value])[fastKey] == value, "\(value)")
        }
    }

    @Test func launchAgentForwardsTheSwitchAndVerificationIntervalToTheProviderJob() {
        let key = Self.key
        let verify = Self.verifyKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(verify))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(key))
        #expect(!WatchdogAgent.passthroughEnvKeys.contains(verify))
        let out = LaunchAgent.passthroughEnvironment(from: [key: "shadow", verify: "16", "UNRELATED_SECRET": "excluded"])
        #expect(out == [key: "shadow", verify: "16"])
        #expect(PromptContractIdentity.gemma4NativeEncoderMode(environment: out) == .shadow)
        let plist = LaunchAgent.makeServicePlist(
            label: "io.darkbloom.provider",
            programArguments: ["/usr/local/bin/darkbloom", "start", "--foreground"],
            logPath: "/tmp/p.log",
            environment: [key: "on", verify: "8", "UNRELATED_SECRET": "excluded"])
        let vars = plist["EnvironmentVariables"] as? [String: String]
        #expect(vars?[key] == "on")
        #expect(vars?[verify] == "8")
        #expect(vars?["UNRELATED_SECRET"] == nil)
        // Unset stays off in the job as in the foreground.
        #expect(PromptContractIdentity.gemma4NativeEncoderMode(
            environment: LaunchAgent.passthroughEnvironment(from: [:])) == .off)
    }
}
