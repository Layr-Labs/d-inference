import MLXLMCommon
@testable import ProviderCore
import Testing

/// `DARKBLOOM_QWEN4_PROMPT_ROOM_MS`: which engine gives room, which one asks.
@Suite("Prompt room roles")
struct PromptRoomTests {
    private static func role(_ model: String, _ value: String?) -> CBv2PromptRoomRole {
        PromptRoom.role(modelID: model, environment: value.map { [PromptRoom.environmentKey: $0] } ?? [:])
    }

    @Test func offUnlessANumberInRange() {
        for value in [nil, "", "0", "-5", "1001", "on", "2.5"] {
            #expect(Self.role("qwen4-35b-a3b", value) == .none, "\(value ?? "unset")")
            #expect(Self.role("gemma-4-26b-qat-4bit", value) == .none, "\(value ?? "unset")")
        }
    }

    @Test func qwen4GivesGemmaAsksAndNobodyElseTakesPart() {
        for model in ["qwen4-35b-a3b", "EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp"] {
            #expect(Self.role(model, " 200 ") == .gives(nanos: 200_000_000))
        }
        #expect(Self.role("gemma-4-26b-qat-4bit", "200") == .asks)
        for model in ["gpt-oss-20b", "qwen3.8-flash-next", "EigenLabs/Qwen3.8-27B-4bit-mtp", "gemma-4-26b"] {
            #expect(Self.role(model, "200") == .none, "\(model)")
        }
    }
}
