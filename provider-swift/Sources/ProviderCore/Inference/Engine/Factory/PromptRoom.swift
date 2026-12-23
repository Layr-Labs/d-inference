import Foundation
import MLXLMCommon
import ProviderCoreFoundation

/// Which engine holds its prompts back for whose (`CBv2PromptRoomRole`): on a
/// Mac that serves both, Qwen4-35B-A3B starts no new prompt piece while a
/// Gemma 4 26B prompt waits for its first word. Beside a Qwen4 that only writes
/// Gemma reads at full pace; beside one that reads too, her slowest first words
/// came later.
///
/// `DARKBLOOM_QWEN4_PROMPT_ROOM_MS`, 1 to 1000: how long at most for each Gemma
/// prompt, from its arrival; a Qwen4 prompt waits at most twice that in all.
/// Unset, 0 or anything else is off.
enum PromptRoom {
    static let environmentKey = "DARKBLOOM_QWEN4_PROMPT_ROOM_MS"
    static let milliseconds = 1 ... 1_000

    static func role(
        modelID: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> CBv2PromptRoomRole {
        guard let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespaces),
            let limit = Int(raw), milliseconds.contains(limit)
        else { return .none }
        if modelID == MTPAcceptancePolicy.gemmaQATModelID { return .asks }
        return Qwen4ModelIdentity.build(for: modelID) == .qwen4MoE35BA3B
            ? .gives(nanos: UInt64(limit) * 1_000_000) : .none
    }
}
