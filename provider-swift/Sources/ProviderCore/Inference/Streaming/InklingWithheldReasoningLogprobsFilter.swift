// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// Relay logprobs for every Inkling 2 request that asks for them, whether its
/// reasoning is returned or withheld (`Inkling2PromptContract.withholdsReasoning`):
/// `logprobs.content` holds the answer's tokens only, so they join to `content`.
/// Inkling does not reason in `<think>` spans: its output is a run of framed messages
/// (`[<|message_model|>NAME]<|content_KIND|>BODY<|end_message|>`, see
/// `Inkling2OutputChannels`), and a thought is a `thinking` message that may
/// come before, between or after answer and call messages.
///
/// Each entry's token text is read by its own `Inkling2OutputChannels`, the
/// lexer the router uses to split the output, so an entry is classified by
/// the message its token lands in, not by matching bytes:
/// - a token read inside an open `text` or call message is returned;
/// - a token read inside a `thinking` message is withheld;
/// - a token that opens, closes or switches a message (the frame markers,
///   including a marker spelled out from ordinary tokens), a header name, text
///   between messages and anything after the output ends is withheld.
/// A marker written inside a body is that body's text, as the router reads
/// it, so it never ends a thought early.
struct InklingWithheldReasoningLogprobsFilter {
    private var channels = Inkling2OutputChannels()

    /// The entries the client may receive.
    mutating func visible(_ entries: [SSETokenLogprob]) -> [SSETokenLogprob] {
        entries.filter { entry in
            let before = channels.openChannel
            _ = channels.parse(entry.token)
            let after = channels.openChannel
            guard let channel = after, channel == before else { return false }
            return channel != .reasoning
        }
    }
}

/// `DARKBLOOM_LOGPROBS_RETURNED_THOUGHT_FILTER`: on (the default), a
/// Qwen4-35B-A3B request (`modelTypes`) that RETURNS its reasoning drops its
/// `<think>` span's tokens from `logprobs.content`, as a withholding request
/// already does, so `logprobs.content` holds the answer's tokens only and
/// joins to `content` (OpenAI's contract). Before, its thought entries reached
/// the client on its first content chunk. Off (`0`, `false`, `no`, `off`,
/// trimmed, any case): those entries return as before. Every other model,
/// Inkling 2 (its own filter) included, is unchanged either way, and withheld
/// reasoning is filtered for every family whatever this switch
/// (`WithheldReasoningLogprobs.forRequest`). Read once per process; the
/// LaunchAgent forwards it.
enum ReturnedThoughtLogprobs {
    static let environmentKey = "DARKBLOOM_LOGPROBS_RETURNED_THOUGHT_FILTER"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])
    /// The model types whose returned thought is filtered: Qwen4-35B-A3B's.
    /// The scheduler passes `thinkSpanReasoning` only for these.
    static let modelTypes = EngineV2Factory.qwen4DecodeStepsDefaultModelTypes

    /// Whether `modelType` (trimmed, any case) is one of `modelTypes`.
    static func applies(toModelType modelType: String?) -> Bool {
        guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return modelTypes.contains(type)
    }

    static func isEnabled(_ value: String?) -> Bool {
        let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }
}

/// The withheld-reasoning logprob filter for one request: Inkling 2's framed
/// messages, or the `<think>` span every other filtering family uses.
enum WithheldReasoningLogprobs {
    case think(WithheldReasoningLogprobsFilter)
    case inkling(InklingWithheldReasoningLogprobsFilter)

    /// nil unless the request asked for logprobs. An Inkling 2 request always
    /// gets its filter: its frame markers and thoughts are never answer
    /// tokens, even when the thought is returned as reasoning. Other families
    /// get the `<think>` span filter when they withhold reasoning, and, with
    /// `ReturnedThoughtLogprobs` on, when they return it too, but only where
    /// the reasoning IS a `<think>` span (`thinkSpanReasoning`; the scheduler
    /// passes it only for `ReturnedThoughtLogprobs.modelTypes`) and the entries
    /// don't ride the reasoning frames (`coversReasoning`: GLM5-Next and
    /// Nemotron Super, `ProviderLoop.logprobsCoverReasoning`). Every other
    /// request builds no filter, as before.
    static func forRequest(
        withholdsReasoning: Bool, logprobs: Bool, inklingChannels: Bool, startsInThought: Bool,
        thinkSpanReasoning: Bool = false, coversReasoning: Bool = false,
        filtersReturnedThought: Bool = ReturnedThoughtLogprobs.enabled
    ) -> WithheldReasoningLogprobs? {
        guard logprobs else { return nil }
        if inklingChannels { return .inkling(InklingWithheldReasoningLogprobsFilter()) }
        guard withholdsReasoning || (filtersReturnedThought && thinkSpanReasoning && !coversReasoning)
        else { return nil }
        return .think(WithheldReasoningLogprobsFilter(startsInThought: startsInThought))
    }

    /// Whether a request's reasoning is a `<think>` span: the `<think>` parser
    /// (`qwen3`, `deepseek_r1`) splits it, and no native channel does (Gemma's
    /// `diffusion_gemma`, MiMo's). Gemma 4 (`gemma4` parser), GPT-OSS
    /// (`harmony`), MiMo and a request without a parser: false.
    static func thinkSpanReasoning(
        parser: ReasoningParserFormat?, nativeGemmaChannels: Bool, nativeMiMoChannels: Bool
    ) -> Bool {
        (parser == .qwen3 || parser == .deepseekR1) && !nativeGemmaChannels && !nativeMiMoChannels
    }

    /// Whether the filter starts inside the thought: the native channel's seed
    /// opens it, or, for a request that RETURNS its reasoning on the raw-text
    /// route (no native seed), the think parser's own seed does: a prompt that
    /// ends with `<think>` (a Qwen template with thinking on). A withholding
    /// request keeps the native seed alone, as before.
    static func startsInThought(nativePrefix: String?, parserSeed: String?, withholdsReasoning: Bool) -> Bool {
        if nativePrefix == ReasoningPromptProbe.thinkOpen { return true }
        return !withholdsReasoning && nativePrefix == nil && parserSeed == ReasoningPromptProbe.thinkOpen
    }

    mutating func visible(_ entries: [SSETokenLogprob]) -> [SSETokenLogprob] {
        switch self {
        case .think(var filter):
            let out = filter.visible(entries)
            self = .think(filter)
            return out
        case .inkling(var filter):
            let out = filter.visible(entries)
            self = .inkling(filter)
            return out
        }
    }
}
