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
    /// on a local server. It only widens `applies`'s coordinator condition;
    /// prod and staging builds never honour the key.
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

    /// When the hold ends: `deadlineMargin` before the first-content
    /// deadline, or `fallbackHold` after `start`, whichever is sooner.
    static func releaseAt(start: ContinuousClock.Instant, deadline: FirstContentDeadline?)
        -> ContinuousClock.Instant
    {
        let fallback = start + fallbackHold
        guard let deadline else { return fallback }
        return min(fallback, deadline.instant - deadlineMargin)
    }

    /// One request's held thought, in stream order.
    struct Gate: Equatable {
        /// When the hold ends by time; nil for a request that holds nothing.
        let releaseAt: ContinuousClock.Instant?
        private(set) var held = ""
        private(set) var released: Bool

        init(releaseAt: ContinuousClock.Instant?) {
            self.releaseAt = releaseAt
            released = releaseAt == nil
        }

        /// Whether the hold is still on.
        var holding: Bool { !released }

        /// Holds `event` while the hold is on and the event is reasoning
        /// alone (the router's reasoning delta); false: send it, after the
        /// held thought (`release()`).
        mutating func holds(_ event: MLXServerGenerationEvent) -> Bool {
            guard !released, case .parsed(let piece) = event, piece.content.isEmpty,
                let reasoning = piece.reasoningContent, !reasoning.isEmpty
            else { return false }
            held += reasoning
            return true
        }

        /// Ends the hold: the held thought as one reasoning event, or none.
        mutating func release() -> [MLXServerGenerationEvent] {
            released = true
            guard !held.isEmpty else { return [] }
            defer { held = "" }
            return [.parsed(.init(content: "", reasoningContent: held))]
        }

        /// The held thought once `now` reaches `releaseAt`, which ends the
        /// hold; none before.
        mutating func expire(now: ContinuousClock.Instant = .now) -> [MLXServerGenerationEvent] {
            guard !released, let releaseAt, now >= releaseAt else { return [] }
            return release()
        }
    }
}
