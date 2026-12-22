// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// Holds the visible thought of an Inkling 2 `tool_choice` `auto` request that
/// declares tools until its first call or answer byte, as
/// `InklingToolHeartbeatHold` holds the heartbeat of a withheld one.
///
/// `InklingAutoCallCheck` refuses a call that breaks the request's declaration
/// only while nothing of the response has left. With reasoning on, the thought
/// streams first, so the response has started before any call exists and every
/// such call leaves as generated, where OpenRouter counts it (UnknownName,
/// SchemaMismatch). Held, the thought leaves just before the call or answer
/// that follows it, so a call that fails its check is refused with nothing
/// sent, and Darkbloom can retry the request on another Mac.
///
/// The hold ends `deadlineMargin` before the request's first-content deadline,
/// or `fallbackHold` after the stream starts, whichever is sooner
/// (`releaseAt`): then the held thought leaves in one piece and streams on as
/// before, and a later call leaves as generated. The engine checks the time
/// at each event it reads, so the margin is wider than the heartbeat's.
/// Only the coordinator serving path holds (a local request has no other Mac
/// to go to). Requests without tools, with `tool_choice` `none`, `required` or
/// a named function, with logprobs, with reasoning withheld, and every other
/// model are unchanged.
///
/// `DARKBLOOM_INKLING_TOOL_REASONING_HOLD`: off by default (unset or any other
/// value streams the thought at once, as in 0.10.20); `1`, `on`, `true` or
/// `yes` (trimmed, any letter case) holds. Measured on a bench Mac, the hold
/// delayed the first visible chunk of reasoning-shown tool requests by about
/// 3 s at the median and 8 s at the 95th percentile, and found no breaking
/// call to refuse, so it stays opt-in. Read once per process.
enum InklingToolReasoningHold {
    static let environmentKey = "DARKBLOOM_INKLING_TOOL_REASONING_HOLD"
    /// The on-words parse of `InklingAutoCallRetry` (off unless an on word).
    static let enabled = InklingAutoCallRetry.isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    /// DEV-CHANNEL LAB SEAM, for measurement only. In a dev-channel build
    /// (`BuildEnvironment.current == .dev`, fixed when the binary is built),
    /// `DARKBLOOM_LAB_REASONING_HOLD_LOCAL=1` (exactly) lets a local, loopback
    /// request hold as a coordinator request does, so the hold can be measured
    /// on a local server. It only widens the coordinator condition of
    /// `applies` and `appliesToGemma`, so each hold's own switch (off by
    /// default) must be on too; prod and staging builds never honour the key.
    static let labLocalEnvironmentKey = "DARKBLOOM_LAB_REASONING_HOLD_LOCAL"
    static let labLocal = labLocalApplies(environment: ProcessInfo.processInfo.environment, channel: BuildEnvironment.current)

    /// Whether the lab seam is on: a dev-channel build and the key set to exactly `1`.
    static func labLocalApplies(environment: [String: String], channel: BuildEnvironment) -> Bool {
        channel == .dev && environment[labLocalEnvironmentKey] == "1"
    }

    /// The held thought leaves this long before the first-content deadline.
    static let deadlineMargin: Duration = .seconds(4)
    /// The hold when the request carries no first-content deadline, or a later one.
    static let fallbackHold: Duration = InklingToolHeartbeatHold.fallbackHold

    /// What a request's gate holds. The request sets it (`applies`,
    /// `appliesToGemma`); it is never read off an event's shape.
    enum Mode: Equatable, Sendable {
        /// Inkling 2's thought: the router's reasoning deltas.
        case inklingReasoning
        /// Gemma 4's thought: answer text from `<|channel>` to `<channel|>`,
        /// which reaches the stream unsplit (the SDK's `gemma4` reasoning
        /// parser splits it downstream), so it starts the response like an
        /// answer would.
        case gemmaThoughtText
    }

    /// Whether this request's visible thought is held: an Inkling 2 stream on
    /// the coordinator path whose `auto` calls are checked before the response
    /// starts, with some tool declared, reasoning shown, and no logprobs.
    static func applies(
        prepared: ToolChoicePromptPolicy.Prepared, nativeInklingChannels: Bool, servesCoordinator: Bool,
        withholdsReasoning: Bool, logprobs: Bool, enabled: Bool = enabled
    ) -> Bool {
        enabled && nativeInklingChannels && servesCoordinator && prepared.validatesAutoCallsBeforeStart
            && prepared.mode == .auto && prepared.tools?.isEmpty == false && !withholdsReasoning && !logprobs
    }

    // MARK: Gemma 4

    /// `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD`: Gemma 4 `auto` tool requests hold
    /// their thought the same way (`Mode.gemmaThoughtText`, `appliesToGemma`),
    /// so `GemmaAutoCallCheck` can refuse a call that follows it and
    /// `GemmaAutoCallRetry` serve it once more on the same Mac. Without the
    /// hold, a thought starts the response, so a call after it leaves unchecked
    /// and OpenRouter counts a schema miss against the endpoint. On unless `0`,
    /// `off`, `false` or `no` (trimmed, any letter case; the off words of
    /// `InklingToolHeartbeatHold`), which stream the thought at once, as in
    /// 0.10.25: a held thought moves its response's first byte to the end of
    /// the thought, bounded as `releaseAt` bounds it. Read once per process.
    static let gemmaEnvironmentKey = "DARKBLOOM_GEMMA_TOOL_REASONING_HOLD"
    static let gemmaEnabled = InklingToolHeartbeatHold.isEnabled(ProcessInfo.processInfo.environment[gemmaEnvironmentKey])
    private static let gemmaModelTypes: Set<String> = ["gemma4", "gemma4_text"]

    /// Whether `modelType` writes its thought as Gemma 4 answer text.
    static func writesGemmaThoughtText(modelType: String?) -> Bool {
        modelType.map(gemmaModelTypes.contains) ?? false
    }

    /// Whether this Gemma 4 request's thought is held (`Mode.gemmaThoughtText`):
    /// a stream on the coordinator path whose `auto` calls are checked before
    /// the response starts (`GemmaAutoCallCheck`), with some tool declared and
    /// no logprobs. Visible and hidden thoughts alike: both reach the stream
    /// as answer text.
    static func appliesToGemma(
        prepared: ToolChoicePromptPolicy.Prepared, gemmaThoughtText: Bool, servesCoordinator: Bool,
        logprobs: Bool, enabled: Bool = gemmaEnabled
    ) -> Bool {
        enabled && gemmaThoughtText && servesCoordinator && prepared.validatesAutoCallsBeforeStart
            && prepared.mode == .auto && prepared.tools?.isEmpty == false && !logprobs
    }

    // MARK: Qwen4

    /// `DARKBLOOM_TOOL_REASONING_HOLD_QWEN4`: Qwen4-35B-A3B `auto` tool requests
    /// hold their visible thought the same way (the native router's reasoning
    /// deltas, `Mode.inklingReasoning`; `appliesToQwen4`), so
    /// `Qwen4AutoCallCheck` can refuse a call that follows it and
    /// `Qwen4AutoCallRetry` serve it once more. Off unless `1`, `on`, `true` or
    /// `yes` (trimmed, any letter case; the opt-in words of
    /// `InklingAutoCallRetry`): a held thought moves the first visible byte of a
    /// reasoning-shown tool request to the end of the thought. An opt-in, so it
    /// is no Qwen4 kill switch and its name stays outside the `DARKBLOOM_QWEN4_`
    /// prefix (`ServingPerformanceProfiles`). Read once per process.
    static let qwen4EnvironmentKey = "DARKBLOOM_TOOL_REASONING_HOLD_QWEN4"
    static let qwen4Enabled = InklingAutoCallRetry.isEnabled(ProcessInfo.processInfo.environment[qwen4EnvironmentKey])

    /// Whether `modelType` is Qwen4-35B-A3B, whose native router sends its
    /// thought as reasoning deltas.
    static func writesQwen4Reasoning(modelType: String?) -> Bool {
        Qwen4AutoCallCheck.covers(modelType: modelType)
    }

    /// Whether this Qwen4 request's visible thought is held
    /// (`Mode.inklingReasoning`): a stream on the coordinator path whose `auto`
    /// calls are checked before the response starts (`Qwen4AutoCallCheck`),
    /// with some tool declared, reasoning shown, and no logprobs.
    static func appliesToQwen4(
        prepared: ToolChoicePromptPolicy.Prepared, qwen4Reasoning: Bool, servesCoordinator: Bool,
        withholdsReasoning: Bool, logprobs: Bool, enabled: Bool = qwen4Enabled
    ) -> Bool {
        enabled && qwen4Reasoning && servesCoordinator && prepared.validatesAutoCallsBeforeStart
            && prepared.mode == .auto && prepared.tools?.isEmpty == false && !withholdsReasoning && !logprobs
    }

    /// The longest a Gemma 4 thought is held (`Mode.gemmaThoughtText`), shorter
    /// than `fallbackHold`: a held thought, a call refused at its end and the
    /// same-Mac retry (`GemmaAutoCallRetry`) must still send a first byte
    /// within OpenRouter's no-byte cut (≈10 s), which applies with or without
    /// a first-content deadline.
    static let gemmaFallbackHold: Duration = .seconds(5)

    /// When the hold ends: `deadlineMargin` before the first-content
    /// deadline, or `fallback` after `start`, whichever is sooner.
    static func releaseAt(start: ContinuousClock.Instant, deadline: FirstContentDeadline?,
                          fallback hold: Duration = fallbackHold) -> ContinuousClock.Instant
    {
        let fallback = start + hold
        guard let deadline else { return fallback }
        return min(fallback, deadline.instant - deadlineMargin)
    }

    /// The hold's cap for a gate of `mode`: `gemmaFallbackHold` for Gemma 4's
    /// thought, `fallbackHold` otherwise.
    static func fallback(for mode: Mode) -> Duration {
        mode == .gemmaThoughtText ? gemmaFallbackHold : fallbackHold
    }

    /// One request's held thought, in stream order.
    struct Gate: Equatable {
        /// When the hold ends by time; nil for a request that holds nothing.
        let releaseAt: ContinuousClock.Instant?
        let mode: Mode
        private(set) var held = ""
        private(set) var released: Bool

        init(releaseAt: ContinuousClock.Instant?, mode: Mode = .inklingReasoning) {
            self.releaseAt = releaseAt
            self.mode = mode
            released = releaseAt == nil
        }

        /// Whether the hold is still on.
        var holding: Bool { !released }

        /// Whether answer text goes through `pass(text:)`: a Gemma 4 gate
        /// whose hold is on.
        var takesText: Bool { mode == .gemmaThoughtText && !released }

        /// Holds `event` while the hold is on and the event is reasoning
        /// alone (the router's reasoning delta) on an Inkling 2 gate; false:
        /// send it, after the held thought (`release()`).
        mutating func holds(_ event: MLXServerGenerationEvent) -> Bool {
            guard !released, mode == .inklingReasoning, case .parsed(let piece) = event, piece.content.isEmpty,
                let reasoning = piece.reasoningContent, !reasoning.isEmpty
            else { return false }
            held += reasoning
            return true
        }

        /// Gemma 4: takes a piece of answer text while the hold is on and
        /// returns what leaves now, in order. Nothing while every byte so far
        /// can still be the thought (leading whitespace, a prefix of
        /// `<|channel>`, an open thought, whitespace after `<channel|>`);
        /// else the held thought as one `.content` event, then the text past
        /// it, which ends the hold. Text that opens no thought leaves at once.
        mutating func pass(text: String) -> [MLXServerGenerationEvent] {
            guard takesText else { return text.isEmpty ? [] : [.content(text)] }
            let pending = held + text
            guard let end = Self.gemmaThoughtEnd(pending) else {
                held = pending
                return []
            }
            released = true
            held = ""
            return [pending[..<end], pending[end...]].filter { !$0.isEmpty }
                .map { MLXServerGenerationEvent.content(String($0)) }
        }

        /// Where `text`, from the start of the answer, stops being a Gemma 4
        /// thought: nil while all of it can still be one, else the first
        /// byte past the thought and the whitespace after it (the start
        /// when it opens none).
        static func gemmaThoughtEnd(_ text: String) -> String.Index? {
            let opener = GemmaAnswerPieces.thoughtOpen, closer = GemmaAnswerPieces.thoughtClose
            guard let first = text.firstIndex(where: { !$0.isWhitespace }) else { return nil }
            let rest = text[first...]
            guard rest.hasPrefix(opener) else { return opener.hasPrefix(rest) ? nil : text.startIndex }
            guard let close = rest.range(of: closer, range: rest.index(first, offsetBy: opener.count)..<rest.endIndex)
            else { return nil }
            return text[close.upperBound...].firstIndex(where: { !$0.isWhitespace })
        }

        /// Ends the hold: the held thought as one event (reasoning on an
        /// Inkling 2 gate, answer text on a Gemma 4 one), or none.
        mutating func release() -> [MLXServerGenerationEvent] {
            released = true
            guard !held.isEmpty else { return [] }
            defer { held = "" }
            switch mode {
            case .inklingReasoning: return [.parsed(.init(content: "", reasoningContent: held))]
            case .gemmaThoughtText: return [.content(held)]
            }
        }

        /// The held thought once `now` reaches `releaseAt`, which ends the
        /// hold; none before.
        mutating func expire(now: ContinuousClock.Instant = .now) -> [MLXServerGenerationEvent] {
            guard !released, let releaseAt, now >= releaseAt else { return [] }
            return release()
        }
    }
}
