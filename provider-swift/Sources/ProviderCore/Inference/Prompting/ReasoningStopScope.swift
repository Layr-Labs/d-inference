// Copyright © 2026 Eigen Labs.
//
// Client stop strings end the answer, never the reasoning before it. Matched
// against all generated text, a stop the model happened to write while it
// reasoned ended the request before any answer: finish_reason "stop",
// reasoning only, empty content. Each scope mirrors the request's reasoning
// parser, so text it returns as reasoning never matches. Tool-call frames don't
// either when the request parses tool calls; otherwise a literal tool tag in an
// answer is text the client receives, so stops still apply.

import Foundation
import MLXLMCommon
import MLXLMServer

enum ReasoningStopScope {
    static let think = CBv2StopStringScope.Span(opener: "<think>", closers: ["</think>"])
    /// The thought of a reader that opens one only before answer text
    /// (`thoughtOpensOnlyBeforeAnswer`): after answer text, a `<think>` is the
    /// answer's text, so stops match through it.
    static let leadingThink = CBv2StopStringScope.Span(
        opener: "<think>", closers: ["</think>"], opensOnlyBeforeText: true)
    /// A call frame opens anywhere in the answer, for the splitter and the tool
    /// parser alike, so its span keeps no such rule.
    static let thinkToolCall = CBv2StopStringScope.Span(
        opener: "<tool_call>", closers: ["</tool_call>"])
    static let gemmaThought = CBv2StopStringScope.Span(opener: "<|channel>", closers: ["<channel|>"])
    static let gemmaToolCall = CBv2StopStringScope.Span(
        opener: "<|tool_call>", closers: ["<tool_call|>"])

    /// The scope for one request. `reasoningPrefix` is the prompt's
    /// `ReasoningPromptProbe` state: an open think block means output starts
    /// inside reasoning. nil keeps the model's scope (GPT-OSS's Harmony final
    /// channel) or, without a reasoning parser, whole-output matching.
    /// `parsesToolCalls` is whether the request has a tool stream handler.
    /// `thoughtOpensOnlyBeforeAnswer`: the reader that splits the output opens
    /// a thought only before answer text (`leadingThink`). The scheduler's loop
    /// exit continuation keeps `think`: its output follows a thought that
    /// opened, after which the scheduler's readers reopen one at a `<think>`.
    static func scope(
        reasoningParser: ReasoningParserFormat?, reasoningPrefix: String?, parsesToolCalls: Bool,
        thoughtOpensOnlyBeforeAnswer: Bool = false
    ) -> CBv2StopStringScope? {
        switch reasoningParser {
        case .qwen3?, .deepseekR1?:
            let thought = thoughtOpensOnlyBeforeAnswer ? leadingThink : think
            return CBv2StopStringScope(
                excluding: parsesToolCalls ? [thought, thinkToolCall] : [thought],
                startingInside: reasoningPrefix == ReasoningPromptProbe.thinkOpen)
        case .gemma4?:
            return CBv2StopStringScope(
                excluding: parsesToolCalls ? [gemmaThought, gemmaToolCall] : [gemmaThought])
        default:
            return nil
        }
    }

    /// Whether the output starts outside a thought and the reader that splits
    /// it, as the scheduler routes it, opens one only before answer text: the
    /// native channel splitter (`nativePrefix`, any value:
    /// `NativeChannelSplitter`), or the SDK's think parser after the prompt's
    /// closed seed (`reasoningPrefix` `<think></think>`), which keeps a
    /// `<think>` that follows content as text. Without either, the parser
    /// starts undecided and opens a thought at any `<think>`. After an open
    /// seed the thought has opened, so every reader reopens one and the scope
    /// keeps `think`.
    static func thoughtOpensOnlyBeforeAnswer(nativePrefix: String?, reasoningPrefix: String?) -> Bool {
        guard reasoningPrefix != ReasoningPromptProbe.thinkOpen else { return false }
        return nativePrefix != nil || reasoningPrefix != nil
    }

    /// Nemotron Super's owner (`NemotronSuperLocalBinding`,
    /// `NemotronSuperLocalImageBinding`) submits past the scheduler, so it got
    /// no scope: a client stop matched inside its `<think>` reasoning and inside
    /// an open `<tool_call>` frame, and a frame a stop cut ended the request as
    /// a malformed call (`NemotronSuperLocalOutput.Failure.malformedToolFrame`).
    /// It now gets the scope its requests would get from the scheduler
    /// (`qwen3` reasoning, `<tool_call>` frames when it declares tools), from
    /// the prompt's tail (`SuperStopScope`). Nil when switched off: the bridge's
    /// own (none), as before.
    ///
    /// Super's channel never opens a thought from the output
    /// (`NemotronSuperReasoningChannel`): with thinking off every byte is
    /// content, and with thinking on every byte after the first `</think>` is.
    /// So unless the prompt opened the thought (its tail, a loop exit's
    /// continuation included, ends outside one), the think span opens only
    /// before answer text (`leadingThink`): a stop after a `<think>` in the
    /// answer matches. A prompt that opened the thought keeps `think`: the span
    /// has opened already, so the rule would change nothing.
    static func nemotronSuper(
        promptTokens: [Int], declaresTools: Bool, tokenizer: any MLXLMCommon.Tokenizer
    ) -> CBv2StopStringScope? {
        guard SuperStopScope.enabled else { return nil }
        let prefix = ReasoningPromptProbe.streamingPrefix(
            reasoningParser: .qwen3, stream: nil, promptTokens: promptTokens,
            decodeTail: { tokenizer.decode(tokenIds: $0, skipSpecialTokens: false) })
        return scope(reasoningParser: .qwen3, reasoningPrefix: prefix, parsesToolCalls: declaresTools,
                     thoughtOpensOnlyBeforeAnswer: prefix != ReasoningPromptProbe.thinkOpen)
    }
}

/// `DARKBLOOM_NATIVE_BLOCK_STOP_SCOPE` (stop strings inside tool frames, gap
/// 2): the native block engine (diffusion Gemma) gets its request's stop scope
/// (`ReasoningStopScope.scope`, `gemma4`: its thought and `<|tool_call>`
/// frames excluded), which the SDK's `CBv2NativeBlockTextDecoder` honors from
/// TESTAUDIT's d2c38fe9 on, so a client stop no longer cuts an open frame.
/// An SDK before that ignores the scope (stops match the whole output) while
/// the bridge's matched-stop replay reads it, so this needs that SDK. Off
/// (`0`, `false`, `no`, `off`): no scope, as before. On by default; read once
/// per process; the LaunchAgent forwards it.
enum NativeBlockStopScope {
    static let environmentKey = "DARKBLOOM_NATIVE_BLOCK_STOP_SCOPE"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }
}

/// `DARKBLOOM_SUPER_STOP_SCOPE` (stop strings inside tool frames, parent's
/// rule: a client stop inside an open tool frame never produces an error
/// frame; stops do not apply inside frames). Nemotron Super's owner submits
/// with the scope every scheduler request gets (`ReasoningStopScope
/// .nemotronSuper`): client stops skip its reasoning and its tool-call frames.
/// Off (`0`, `false`, `no`, `off`): no scope, as before. On by default; read
/// once per process; the LaunchAgent forwards it.
enum SuperStopScope {
    static let environmentKey = "DARKBLOOM_SUPER_STOP_SCOPE"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }
}
