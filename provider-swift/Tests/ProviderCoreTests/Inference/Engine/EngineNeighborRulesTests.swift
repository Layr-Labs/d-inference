import MLXLMCommon
@testable import ProviderCore
import Testing

/// `DARKBLOOM_QWEN4_PROMPT_ROOM_MS` and `DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY`:
/// what Qwen4's engine does for Gemma's, and that Gemma's needs no switch.
@Suite("Engine neighbor rules")
struct EngineNeighborRulesTests {
    private static let (qwen, gemma) = ("qwen4-35b-a3b", "gemma-4-26b-qat-4bit")
    private static let (room, masks) = (EngineNeighborRules.promptRoomKey, EngineNeighborRules.stepMasksKey)

    private static func rules(_ model: String, _ environment: [String: String]) -> EngineNeighborRules {
        EngineNeighborRules.rules(modelID: model, environment: environment)
    }

    @Test func qwen4DoesNothingUnlessItsSwitchesSay() {
        #expect(Self.rules(Self.qwen, [:]) == .none)
        for value in ["", "0", "-5", "1001", "on", "2.5"] {
            #expect(Self.rules(Self.qwen, [Self.room: value]) == .none, "\(value)")
        }
        for value in ["", "0", "true", "on", "2"] {
            #expect(Self.rules(Self.qwen, [Self.masks: value]) == .none, "\(value)")
        }
    }

    @Test func eachSwitchTurnsOnItsOwnRule() {
        for model in [Self.qwen, "EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp"] {
            #expect(Self.rules(model, [Self.room: " 200 "])
                == .init(promptRoom: .gives(nanos: 200_000_000)))
            #expect(Self.rules(model, [Self.masks: "1"]) == .init(stepMasksMakeWay: true))
            #expect(Self.rules(model, [Self.room: "200", Self.masks: "1"])
                == .init(promptRoom: .gives(nanos: 200_000_000), stepMasksMakeWay: true))
        }
    }

    /// Gemma's side depends on no key: Qwen4's profile may take its own away.
    @Test func gemmaAlwaysAnnouncesAndAsks() {
        for environment in [[:], [Self.room: "200", Self.masks: "1"], [Self.room: "0", Self.masks: "0"]] {
            #expect(Self.rules(Self.gemma, environment)
                == .init(promptRoom: .asks, announcesRequests: true))
        }
    }

    @Test func nobodyElseTakesPart() {
        for model in ["gpt-oss-20b", "qwen3.8-flash-next", "EigenLabs/Qwen3.8-27B-4bit-mtp", "gemma-4-26b"] {
            #expect(Self.rules(model, [Self.room: "200", Self.masks: "1"]) == .none, "\(model)")
        }
    }

    @Test func theRulesReachTheLoop() {
        var config = CBv2EngineLoopConfig()
        #expect(config.promptRoom == .none && !config.announcesRequests && !config.stepMasksMakeWay)
        Self.rules(Self.qwen, [Self.room: "50", Self.masks: "1"]).apply(to: &config)
        #expect(config.promptRoom == .gives(nanos: 50_000_000) && config.stepMasksMakeWay)
        #expect(!config.announcesRequests)
        Self.rules(Self.gemma, [:]).apply(to: &config)
        #expect(config.promptRoom == .asks && config.announcesRequests && !config.stepMasksMakeWay)
    }
}
