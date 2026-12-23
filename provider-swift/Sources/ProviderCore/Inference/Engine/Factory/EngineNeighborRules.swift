import Foundation
import MLXLMCommon
import ProviderCoreFoundation

/// What Qwen4-35B-A3B does for Gemma 4 26B on a Mac that serves both. Gemma's
/// engine always tells the process when it has requests and which prompt waits;
/// that alone changes nothing. Two switches, read for Qwen4's engine only,
/// decide whether it acts on it:
///
/// - `DARKBLOOM_QWEN4_PROMPT_ROOM_MS`, 1 to 1000: it starts no new prompt piece
///   while a Gemma prompt waits for its first word, at most this long for each
///   from its arrival, and at most twice that for a Qwen4 prompt in all.
/// - `DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY=1`: while Gemma has requests, and half
///   a second longer, it draws JSON answers after the step instead of under masks
///   in it (`DARKBLOOM_QWEN4_MTP_GRAMMAR_STEP_MASKS`). Gemma runs in the gaps
///   that leaves on the GPU.
///
/// Any other value, or none, is off. Neither changes an answer.
struct EngineNeighborRules: Equatable, Sendable {
    static let promptRoomKey = "DARKBLOOM_QWEN4_PROMPT_ROOM_MS"
    static let promptRoomMilliseconds = 1 ... 1_000
    static let stepMasksKey = "DARKBLOOM_QWEN4_STEP_MASKS_MAKE_WAY"

    var promptRoom: CBv2PromptRoomRole = .none
    var announcesRequests = false
    var stepMasksMakeWay = false

    static let none = EngineNeighborRules()

    static func rules(
        modelID: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> EngineNeighborRules {
        if modelID == MTPAcceptancePolicy.gemmaQATModelID {
            return EngineNeighborRules(promptRoom: .asks, announcesRequests: true)
        }
        guard Qwen4ModelIdentity.build(for: modelID) == .qwen4MoE35BA3B else { return .none }
        func value(_ key: String) -> String? {
            environment[key]?.trimmingCharacters(in: .whitespaces)
        }
        var rules = EngineNeighborRules()
        if let limit = value(promptRoomKey).flatMap(Int.init), promptRoomMilliseconds.contains(limit) {
            rules.promptRoom = .gives(nanos: UInt64(limit) * 1_000_000)
        }
        rules.stepMasksMakeWay = value(stepMasksKey) == "1"
        return rules
    }

    func apply(to config: inout CBv2EngineLoopConfig) {
        config.promptRoom = promptRoom
        config.announcesRequests = announcesRequests
        config.stepMasksMakeWay = stepMasksMakeWay
    }
}
