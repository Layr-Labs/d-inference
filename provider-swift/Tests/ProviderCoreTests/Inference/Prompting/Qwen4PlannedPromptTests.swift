import Foundation
import MLXLMCommon
import Testing
@testable import ProviderCore

// Rust Planner::fixture_plan, rel14 RC f59d4ea1, qwen4-native-encoder-v1.
// All eleven plans are shorter than one 256-token block; compare every ID.
struct Qwen4PlannedPromptTests {
    private static let off = [248045, 8678, 198, 24342, 286, 4879, 369, 716, 310, 974, 13, 248046,
        198, 248045, 846, 198, 15666, 440, 1066, 279, 3299, 6105, 13, 3437, 1829, 369, 264, 2708,
        59024, 12515, 30, 248046, 198, 248045, 74455, 198, 248068, 248069]
    private static let high = [248045, 8678, 198, 24342, 286, 4879, 369, 716, 310, 1496, 13, 248046,
        198, 248045, 846, 198, 15666, 440, 1066, 279, 3299, 6105, 13, 3437, 1829, 369, 264, 2708,
        59024, 12515, 30, 248046, 198, 248045, 74455, 198, 248068]
    private static let tool = [248045, 8678, 198, 24342, 286, 4879, 369, 716, 310, 974, 13, 248046,
        198, 248045, 846, 198, 3840, 279, 8831, 303, 11751, 13, 248046, 198, 248045, 74455, 198,
        248068, 248069, 248058, 198, 27, 1628, 28, 14764, 29, 198, 27, 15704, 28, 8656, 29, 198,
        57590, 198, 510, 15704, 29, 198, 27, 15704, 28, 24826, 29, 198, 2827, 198, 510, 15704, 29,
        198, 510, 1628, 29, 198, 248059, 248046, 198, 248045, 13766, 198, 4754, 3757, 763, 17, 15,
        1288, 4921, 763, 2827, 92, 198, 248046, 198, 248045, 846, 198, 33963, 1066, 279, 9039, 13,
        248046, 198, 248045, 74455, 198, 248068, 248069]

    @Test func sidecarPlans() async throws {
        let type = "qwen4_moe"
        let directory = ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR"]
        let tokenizer = try await Qwen4PlannedPromptTests.load(directory)
        let simple = #"[{"role":"user","content":"Answer with just the word blue. What color is a clear daytime sky?"}]"#
        let history = #"""
        [{"role":"user","content":"Check the weather in Paris."},
         {"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"weather","arguments":"{\"city\":\"Paris\",\"units\":null}"}}]},
         {"role":"tool","tool_call_id":"call_1","content":"{\"temp\":20,\"alert\":null}"},
         {"role":"user","content":"Give just the temperature."}]
        """#
        let cases = [
            ("limit128", #", "max_tokens":128"#, Self.off), ("limit1024", #", "max_tokens":1024"#, Self.off),
            ("limit1025", #", "max_tokens":1025"#, Self.high), ("logprobs", #", "logprobs":true"#, Self.off),
            ("both", #", "max_tokens":128,"logprobs":true"#, Self.off),
            ("large_logprobs", #", "max_tokens":1025,"logprobs":true"#, Self.off),
            ("explicit_on", #", "max_tokens":128,"enable_thinking":true"#, Self.high),
            ("explicit_off", #", "max_tokens":1025,"enable_thinking":false"#, Self.off),
            ("kwargs_on", #", "max_tokens":128,"chat_template_kwargs":{"enable_thinking":true}"#, Self.high),
            ("no_limit", "", Self.high), ("tool_null", #", "max_tokens":128"#, Self.tool),
        ]
        for (name, options, expected) in cases {
            let messages = name == "tool_null" ? history : simple
            let body = #"{"model":"qwen4-35b-a3b","temperature":0,"messages":\#(messages)\#(options)}"#
            let inbound = try ProviderLoop.decodeInboundChatRequest(Data(body.utf8))
            let request = inbound.request
            let controls = inbound.extensions.templateControls.servingCoordinatorRequest(planned: true)
            let context = MultiModelBatchSchedulerEngine.templateAdditionalContext(for: request, controls: controls, modelType: type)
            #expect((context?["enable_thinking"] as? Bool ?? true) == (expected == Self.high), "\(name)")
            if let tokenizer {
                let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: type)
                let ids = try ProviderPromptContractPipeline.tokenize(prepared: prepared, request: request,
                    tokenizer: tokenizer, modelType: type, templateControls: controls, promptCacheScope: "qualification-tenant")
                #expect(ids == expected, "\(name)")
            }
        }
    }

    private static func load(_ path: String?) async throws -> (any MLXLMCommon.Tokenizer)? {
        guard let path else { return nil }
        let root = URL(fileURLWithPath: path)
        #expect(try PromptContractIdentity.compute(modelDirectory: root) == "cab63afbae2e3605e034220bc7d0ad2f445bbbd1fbaebe170e7cc36a8c2776f7")
        return try await LocalTokenizerLoader().load(from: root)
    }
}
