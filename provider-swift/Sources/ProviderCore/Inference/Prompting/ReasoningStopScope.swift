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
    static func scope(
        reasoningParser: ReasoningParserFormat?, reasoningPrefix: String?, parsesToolCalls: Bool
    ) -> CBv2StopStringScope? {
        switch reasoningParser {
        case .qwen3?, .deepseekR1?:
            return CBv2StopStringScope(
                excluding: parsesToolCalls ? [think, thinkToolCall] : [think],
                startingInside: reasoningPrefix == ReasoningPromptProbe.thinkOpen)
        case .gemma4?:
            return CBv2StopStringScope(
                excluding: parsesToolCalls ? [gemmaThought, gemmaToolCall] : [gemmaThought])
        default:
            return nil
        }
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
    static func nemotronSuper(
        promptTokens: [Int], declaresTools: Bool, tokenizer: any MLXLMCommon.Tokenizer
    ) -> CBv2StopStringScope? {
        guard SuperStopScope.enabled else { return nil }
        let prefix = ReasoningPromptProbe.streamingPrefix(
            reasoningParser: .qwen3, stream: nil, promptTokens: promptTokens,
            decodeTail: { tokenizer.decode(tokenIds: $0, skipSpecialTokens: false) })
        return scope(reasoningParser: .qwen3, reasoningPrefix: prefix, parsesToolCalls: declaresTools)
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
