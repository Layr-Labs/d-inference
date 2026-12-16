// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// `DARKBLOOM_GEMMA4_NATIVE_ENCODER`: Gemma 4's native zero-Jinja chat encoder
/// is opt-in (`off` default, `shadow` compares off-path while swift-jinja
/// serves, `on` serves it with fallback). `off` and `shadow` keep the shared
/// prompt-contract renderer; `on` names `gemma4-native-encoder-v1` for
/// `gemma4`/`gemma4_text`.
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

    @Test func rendererIdentityChangesOnlyWhileOnWithPinnedTemplate() {
        let pinned = PromptContractIdentity.gemma4NativeEncoderTemplateSHA256
        let nonQAT = "85a08664d16d8f3be4416c92427b3ac10df1024ac566cc0b4bc3bab409393f98"
        #expect(pinned == "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413")
        #expect(PromptContractIdentity.gemma4NativeEncoderTemplateSHA256s == Set([pinned, nonQAT]))
        for hash in [pinned, nonQAT] {
            for type in ["gemma4", "gemma4_text"] {
                #expect(PromptContractIdentity.renderer(modelType: type, templateSHA256: hash, environment: [:])
                    == PromptContractIdentity.rendererVersion, "\(type) \(hash)")
                #expect(PromptContractIdentity.renderer(
                    modelType: type, templateSHA256: hash, environment: [Self.key: "off"])
                    == PromptContractIdentity.rendererVersion, "\(type) \(hash)")
                #expect(PromptContractIdentity.renderer(
                    modelType: type, templateSHA256: hash, environment: [Self.key: "shadow"])
                    == PromptContractIdentity.rendererVersion, "\(type) \(hash)")
                #expect(PromptContractIdentity.renderer(
                    modelType: type, templateSHA256: hash, environment: [Self.key: "on"])
                    == PromptContractIdentity.gemma4NativeEncoderRenderer, "\(type) \(hash)")
            }
        }
        for type in ["gemma4", "gemma4_text"] {
            // Environment alone never claims native: a supported template hash is
            // required, so an unpinned/mutated artifact stays on swift-jinja.
            #expect(PromptContractIdentity.renderer(modelType: type, environment: [Self.key: "on"])
                == PromptContractIdentity.rendererVersion)
            #expect(PromptContractIdentity.renderer(
                modelType: type, templateSHA256: String(repeating: "a", count: 64),
                environment: [Self.key: "on"]) == PromptContractIdentity.rendererVersion)
        }
        for type in ["gemma4_vision", "diffusion_gemma", "qwen3_5"] {
            for environment in [[:], [Self.key: "on"], [Self.key: "0"]] {
                #expect(PromptContractIdentity.renderer(
                    modelType: type, templateSHA256: pinned, environment: environment)
                    == PromptContractIdentity.rendererVersion, "\(type)")
            }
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
