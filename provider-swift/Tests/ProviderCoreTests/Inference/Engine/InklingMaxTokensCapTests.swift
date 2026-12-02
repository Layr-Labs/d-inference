import Foundation
import MLXLMServer
import Testing

@testable import ProviderCore

/// Inkling 2's engine output cap (`InklingMaxTokensCap`): off unless the
/// Mac's key sets a positive number; it lowers only an Inkling 2 request that
/// is not a pair's and asks for more than the cap or names no limit; the
/// profile records it; and with no key a request is untouched, byte for byte.
@Suite("Inkling 2 max-tokens cap")
struct InklingMaxTokensCapTests {
    static let type = "inkling2_loop"

    static func body(_ extra: [String: Any] = [:]) throws -> Data {
        var body: [String: Any] = [
            "model": "thinkingmachines/Inkling-2-Mini", "messages": [["role": "user", "content": "Solve it."]],
            "temperature": 0.6,
        ]
        body.merge(extra) { _, new in new }
        return try JSONSerialization.data(withJSONObject: body)
    }

    static func request(maxTokens: Int?) throws -> OpenAIChatCompletionRequest {
        var extra: [String: Any] = [:]
        if let maxTokens { extra["max_tokens"] = maxTokens }
        return try ProviderLoop.decodeOpenAIRequest(body(extra), modelType: type)
    }

    static func bytes(_ request: OpenAIChatCompletionRequest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(request)
    }

    @Test func theKeyIsOffUnlessAPositiveNumber() {
        let key = InklingMaxTokensCap.environmentKey
        #expect(key == "DARKBLOOM_INKLING_MAX_TOKENS_CAP")
        #expect(InklingMaxTokensCap.macCap(environment: [:]) == nil)
        for raw in ["", " ", "0", "off", "OFF", "no", "false", "-5", "1.5", "32k", "abc"] {
            #expect(InklingMaxTokensCap.macCap(environment: [key: raw]) == nil, "\(raw)")
        }
        #expect(InklingMaxTokensCap.macCap(environment: [key: "32768"]) == 32_768)
        #expect(InklingMaxTokensCap.macCap(environment: [key: " 16384 "]) == 16_384)
    }

    /// The startup line: none with the key unset, so a Mac without it logs
    /// nothing new; the cap when set; 'invalid, ignored' otherwise.
    @Test func theStartupLineIsOnlyForASetKey() {
        let key = InklingMaxTokensCap.environmentKey
        #expect(InklingMaxTokensCap.startupLine(environment: [:]) == nil)
        #expect(InklingMaxTokensCap.startupLine(environment: ["DARKBLOOM_INKLING_THOUGHT_BUDGET": "256"]) == nil)
        #expect(
            InklingMaxTokensCap.startupLine(environment: [key: "32768"]) == "DARKBLOOM_INKLING_MAX_TOKENS_CAP=32768")
        #expect(InklingMaxTokensCap.startupLine(environment: [key: " 512 "]) == "DARKBLOOM_INKLING_MAX_TOKENS_CAP=512")
        for raw in ["", "0", "off", "-5", "32k"] {
            #expect(
                InklingMaxTokensCap.startupLine(environment: [key: raw])
                    == "DARKBLOOM_INKLING_MAX_TOKENS_CAP: invalid, ignored", "\(raw)")
        }
        // What `darkbloom start` logs and echoes (`InklingStartupNotices`): both keys in order, and an ignored
        // value by the key's name only, never the raw value.
        let budget = InklingThoughtBudget.environmentKey
        let both = InklingStartupNotices.messages(environment: [key: "32768", budget: "16384"]).map { $0.text }
        let order = ["DARKBLOOM_INKLING_THOUGHT_BUDGET=16384", "DARKBLOOM_INKLING_MAX_TOKENS_CAP=32768"]
        #expect(both == order)
        let ignored = InklingStartupNotices.messages(environment: [key: "raw-value-9"])
        let want = [InklingStartupNotices.Notice(
            warning: true, text: "DARKBLOOM_INKLING_MAX_TOKENS_CAP: invalid, ignored")]
        #expect(ignored == want)
        let leaked = ignored.filter { $0.text.contains("raw-value-9") }
        #expect(leaked.isEmpty)
    }

    @Test func theCapLowersOnlyARequestAboveIt() {
        func clamped(_ requested: Int?) -> Int? {
            InklingMaxTokensCap.clamped(modelType: Self.type, requested: requested, servesPair: false, cap: 16_384)
        }
        #expect(clamped(65_536) == 16_384)
        #expect(clamped(16_385) == 16_384)
        #expect(clamped(16_384) == nil)
        #expect(clamped(1_000) == nil)
        #expect(clamped(1) == nil)
    }

    /// A request that names no limit would get the engine's default, cut to
    /// the window; with a cap it asks for the cap.
    @Test func anOmittedMaxTokensGetsTheCap() {
        #expect(InklingMaxTokensCap.clamped(
            modelType: Self.type, requested: nil, servesPair: false, cap: 32_768) == 32_768)
    }

    @Test func otherModelsKeepTheirMaxTokens() {
        let types: [String?] = ["gemma4", "qwen3_5", "gpt_oss", "mimo_v2", nil]
        for type in types {
            #expect(InklingMaxTokensCap.clamped(
                modelType: type, requested: 65_536, servesPair: false, cap: 16_384) == nil, "\(type ?? "nil")")
            #expect(InklingMaxTokensCap.clamped(
                modelType: type, requested: nil, servesPair: false, cap: 16_384) == nil, "\(type ?? "nil")")
        }
    }

    /// A pair's request is never capped, as the thought budget never applies
    /// to one: both Macs keep the client's limit.
    @Test func aPairsRequestIsNeverCapped() throws {
        #expect(InklingMaxTokensCap.clamped(
            modelType: Self.type, requested: 65_536, servesPair: true, cap: 16_384) == nil)
        #expect(InklingMaxTokensCap.clamped(
            modelType: Self.type, requested: nil, servesPair: true, cap: 16_384) == nil)
        let original = try Self.request(maxTokens: 65_536)
        var request = original
        #expect(InklingMaxTokensCap.apply(to: &request, modelType: Self.type, servesPair: true, cap: 16_384) == nil)
        #expect(try Self.bytes(request) == Self.bytes(original))
    }

    /// `max_completion_tokens` cannot pass the cap: the local path folds it
    /// into max_tokens when decoding (`LocalChatRequest`), and the request
    /// type has no other output limit, so a coordinator request that names
    /// only it reaches the cap as 'no limit' and gets the cap.
    @Test func maxCompletionTokensCannotPassTheCap() throws {
        let data = try Self.body(["max_completion_tokens": 65_536])
        var coordinator = try ProviderLoop.decodeOpenAIRequest(data, modelType: Self.type)
        #expect(InklingMaxTokensCap.apply(
            to: &coordinator, modelType: Self.type, servesPair: false, cap: 16_384) == 16_384)
        #expect(coordinator.maxTokens == 16_384)
        var local = try JSONDecoder().decode(LocalChatRequest.self, from: data).request
        #expect(local.maxTokens == 65_536)
        #expect(InklingMaxTokensCap.apply(to: &local, modelType: Self.type, servesPair: false, cap: 16_384) == 16_384)
        #expect(local.maxTokens == 16_384)
    }

    /// No key, no change: every request, whatever it asks, leaves `apply`
    /// exactly as it came in, byte for byte; so does any other model with a cap.
    @Test func withNoKeyTheRequestIsUnchanged() throws {
        for maxTokens in [nil, 1, 1_000, 16_384, 65_536] as [Int?] {
            let original = try Self.request(maxTokens: maxTokens)
            var request = original
            #expect(InklingMaxTokensCap.apply(to: &request, modelType: Self.type, servesPair: false, cap: nil) == nil)
            #expect(request == original)
            #expect(try Self.bytes(request) == Self.bytes(original))
            var other = original
            #expect(InklingMaxTokensCap.apply(to: &other, modelType: "gemma4", servesPair: false, cap: 16_384) == nil)
            #expect(try Self.bytes(other) == Self.bytes(original))
        }
    }

    /// With a cap, only `max_tokens` changes: the rest of the request is the
    /// client's, byte for byte.
    @Test func applyLowersOnlyMaxTokens() throws {
        let original = try Self.request(maxTokens: 65_536)
        var request = original
        #expect(InklingMaxTokensCap.apply(to: &request, modelType: Self.type, servesPair: false, cap: 32_768) == 32_768)
        #expect(request.maxTokens == 32_768)
        var restored = request
        restored.maxTokens = original.maxTokens
        #expect(try Self.bytes(restored) == Self.bytes(original))
        var omitted = try Self.request(maxTokens: nil)
        #expect(InklingMaxTokensCap.apply(to: &omitted, modelType: Self.type, servesPair: false, cap: 32_768) == 32_768)
        #expect(omitted.maxTokens == 32_768)
    }

    @Test func theProfileRecordsTheCapOnlyWhenApplied() throws {
        let builder = RequestProfileBuilder()
        let quiet = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(builder.wireObject())) as? [String: Any]
        #expect(quiet?["max_tokens_cap"] == nil)
        builder.set(.maxTokensCap, 32_768)
        let object = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(builder.wireObject())) as? [String: Any]
        #expect(object?["max_tokens_cap"] as? Int64 == 32_768)
    }

    /// The pairing rule the NOTES state, C >= B + the answer's cap + a margin,
    /// rests on the continuation's answer cap.
    @Test func thePairingRuleRestsOnTheAnswerCap() {
        #expect(GenerationLoopExitThinkingPolicy.answerTokenLimit == 8_192)
    }

    @Test func theKeyReachesTheLaunchAgent() {
        let key = InklingMaxTokensCap.environmentKey
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "32768"])[key] == "32768")
        #expect(LaunchAgent.passthroughEnvironment(from: [:])[key] == nil)
    }
}
