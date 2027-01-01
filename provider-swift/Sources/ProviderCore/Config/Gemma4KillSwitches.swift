// Copyright © 2026 Eigen Labs.
import Foundation

/// Gemma 4 runtime switches classified for reviewed serving profiles, like
/// `Qwen4KillSwitches`: kernel, fusion, scheduling and default-off switches at
/// their restoring or default value keep a profile; on values, geometry/capacity
/// overrides and unknown keys drop it. Provider-side parser/prompt switches are
/// pinned to the provider version and keep it at their default/restoring values.
public enum Gemma4KillSwitches {
    public enum Restore: Sendable, Equatable {
        case zero
        case offWord
        case exactly(String)
        case oneOf([String])
    }

    public struct Switch: Sendable, Equatable {
        public let key: String
        public let restore: Restore
        public let changesCapacity: Bool
        public let onByDefault: Bool

        init(
            _ key: String, _ restore: Restore, capacity: Bool = false, onByDefault: Bool = false
        ) {
            self.key = key
            self.restore = restore
            self.changesCapacity = capacity
            self.onByDefault = onByDefault
        }

        public var restoringValue: String {
            switch restore {
            case .zero: "0"
            case .offWord: "0"
            case .exactly(let value): value
            case .oneOf(let values): values.first ?? ""
            }
        }

        public var restoringValues: [String] {
            switch restore {
            case .zero: ["0"]
            case .offWord: ["0"]
            case .exactly(let value): [value]
            case .oneOf(let values): values
            }
        }

        public func restores(_ value: String) -> Bool {
            switch restore {
            case .zero: value == "0"
            case .exactly(let restoring): value == restoring
            case .oneOf(let restoring): restoring.contains(value)
            case .offWord:
                ["0", "false", "no", "off"].contains(
                    value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
        }
    }

    public static let all: [Switch] = [
        // T3-CB decode scaling opt-ins (default off, restored/default values keep).
        Switch("DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE", .offWord),
        Switch("DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS", .offWord),
        Switch("DARKBLOOM_GEMMA4_CERTIFIED_HEAD", .offWord),
        Switch("DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW", .offWord),
        Switch("DARKBLOOM_GEMMA4_CERTIFIED_HEAD_TEMPERATURE", .offWord),
        Switch("DARKBLOOM_GEMMA4_PARALLEL_ARGMAX", .offWord),
        Switch("DARKBLOOM_GEMMA4_IDLE_WAKE", .offWord),
        Switch("DARKBLOOM_GEMMA4_IDLE_WAKE_LONG_BACKOFF", .offWord),
        Switch("DARKBLOOM_GEMMA4_IDLE_WAKE_COALESCE", .offWord),
        Switch("DARKBLOOM_CBV2_STEP_HOTPATH", .offWord),
        // Gemma 4 prefill, decode and MTP switches.
        Switch("DARKBLOOM_GEMMA4_NAX_ROW_MAP", .oneOf(["0", ""]), onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_CB_OPS", .oneOf(["0", "100"])),
        Switch("DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_NAX_GROUP32", .offWord),
        Switch("DARKBLOOM_GEMMA4_PREFILL_BLOCK_GROUP", .oneOf(["0", "1"]), onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_FUSED_EXPERT_REDUCTION", .exactly("0"), onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_FUSED_NORMS", .exactly("0")),
        Switch("DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE", .exactly("0"), onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_FUSED_ROUTING", .exactly("0"), onByDefault: true),
        Switch("DARKBLOOM_EXACT_GEGLU", .exactly("0"), onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM", .exactly("0"), onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_JOINED_READS", .exactly("0")),
        Switch("DARKBLOOM_GEMMA4_EXPERT_FRONT", .exactly("0")),
        Switch("DARKBLOOM_GEMMA4_EXPERT_DOWN", .exactly("0")),
        Switch("DARKBLOOM_GEMMA4_FEWER_LAUNCHES_FROM_ROWS", .oneOf(["0", "1"])),
        Switch("DARKBLOOM_CBV2_TOPP_DRAW", .exactly("0")),
        Switch("DARKBLOOM_CBV2_TOPP_VERIFY", .exactly("0")),
        Switch("DARKBLOOM_GEMMA_LAYER_SUBMIT", .offWord),
        Switch("DARKBLOOM_GEMMA_MTP_LONE_ROW", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_MTP_TWO_DRAFTS", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_MTP_M5_ULTRA_LONE_ROW", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_MTP_GROUP_DRAFTS", .oneOf(["0", "1"])),
        Switch("DARKBLOOM_GEMMA_MTP_JSON_DRAFTS", .oneOf(["0", "1", "2"])),
        Switch("DARKBLOOM_GEMMA_MTP_MAX_PROMPT_TOKENS", .oneOf(["0", "16384"])),
        Switch("DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS", .oneOf(["0", "2"])),
        Switch("DARKBLOOM_GEMMA4_MTP_COUPLED", .offWord),
        Switch("DARKBLOOM_GEMMA4_MTP_DRAFTS_AHEAD", .oneOf(["0", "1"])),
        Switch("DARKBLOOM_GEMMA4_MTP_WIDE_WINDOWS", .oneOf(["0", "1"])),
        Switch("DARKBLOOM_GEMMA4_MTP_ROUND_COSTS", .offWord),
        Switch("DARKBLOOM_GEMMA4_MTP_ROUND_COST_FACTORS", .offWord),
        Switch("DARKBLOOM_GEMMA4_MTP_EXACT_JSON", .oneOf(["0", "1"])),
        // Provider-side MTP admission; capacity changes drop the profile.
        Switch("DARKBLOOM_GEMMA_NATIVE_ROWS_BEFORE_ASSISTANT", .offWord, capacity: true, onByDefault: true),
        // Provider-side Gemma prompt/parser switches (pinned to providerVersion).
        Switch("DARKBLOOM_GEMMA_SCHEMA_COERCION", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_REOPENED_THOUGHTS", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA4_NATIVE_ENCODER", .oneOf(["off", "shadow", ""])),
        Switch("DARKBLOOM_GEMMA_JSON_ANSWERS", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_PROMPT_CONTRACT_V2", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_AUTO_CALL_RETRY", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_AUTO_CALL_CHECK", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_TOOL_REASONING_HOLD", .offWord, onByDefault: true),
        Switch("DARKBLOOM_GEMMA_COMPAT_SCHEMA_READING", .offWord),
        Switch("DARKBLOOM_GEMMA_QUOTED_LITERALS", .offWord),
        Switch("DARKBLOOM_GEMMA_FORMAT_RESAMPLE", .offWord),
        Switch("DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY", .offWord),
        Switch("DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT", .offWord),
        Switch("DARKBLOOM_GEMMA_GRAMMAR_TEXT", .offWord),
        Switch("DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR", .offWord),
        Switch("DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS", .offWord),
        Switch("DARKBLOOM_GEMMA_MEDIA_PREP_STREAM", .offWord),
    ]

    static let byKey: [String: Switch] = Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) })

    /// Provider-config projections are not operator runtime tuning and do not
    /// disqualify a reviewed profile by themselves.
    static let ignoredServingProfileKeys: Set<String> = ["DARKBLOOM_GEMMA4_PREFILL_CHUNK_EVAL"]

    static func keepsServingProfile(key: String, value: String) -> Bool {
        if ignoredServingProfileKeys.contains(key) { return true }
        guard let entry = byKey[key], !entry.changesCapacity else { return false }
        return entry.restores(value) || (entry.onByDefault && value == "1")
    }
}
