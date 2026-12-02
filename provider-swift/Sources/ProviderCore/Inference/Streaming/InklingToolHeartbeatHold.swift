// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMServer

/// Holds the withheld-reasoning heartbeat (`InklingWithheldReasoningHeartbeat`)
/// of an Inkling 2 request that declares tools until its first call or answer
/// byte.
///
/// The heartbeat is output the coordinator commits to. Sent as soon as the
/// model starts its hidden thought, it commits the response before any call
/// exists, so a call that then fails its checks (a frame that does not parse,
/// a refused streamed call) breaks a started response instead of being refused
/// while the coordinator can still send the request to another Mac. Held, a
/// call or an answer goes out first and the heartbeat is dropped; a call that
/// fails before then is refused with nothing sent.
///
/// The hold ends shortly before the request's first-content deadline
/// (`deadlineMargin` before `FirstContentDeadline.instant`), or `fallbackHold`
/// after the stream starts when the request carries none, whichever is sooner:
/// then the heartbeat goes out as before, so a long thought still reaches the
/// coordinator in time. Requests without tools, with `tool_choice` `none`, and
/// every other model are unchanged.
///
/// `DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD`: unset or any other value holds it;
/// `0`, `off`, `false` or `no` (trimmed, any letter case) sends it at once, as
/// in 0.10.19. Read once per process.
enum InklingToolHeartbeatHold {
    static let environmentKey = "DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    /// The held heartbeat goes out this long before the first-content deadline.
    static let deadlineMargin: Duration = .seconds(2)
    /// The hold when the request carries no first-content deadline.
    static let fallbackHold: Duration = .seconds(8)
    /// The hold's end in the frame stream. Never an SSE frame (those start
    /// `data: `), so no encoder writes it.
    static let releaseFrame = "darkbloom:inkling-tool-heartbeat-release"

    static func isEnabled(_ value: String?) -> Bool {
        guard let value else { return true }
        let word = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "off", "false", "no"].contains(word)
    }

    /// Whether this request's heartbeat is held: Inkling 2, some tool
    /// declared, and a tool choice other than `none`.
    static func applies(
        to request: OpenAIChatCompletionRequest, modelType: String?, enabled: Bool = enabled
    ) -> Bool {
        guard enabled, Inkling2PromptContract.applies(modelType: modelType),
            let tools = request.tools, !tools.isEmpty
        else { return false }
        if case .some(.mode(let mode)) = request.toolChoice, mode == .none { return false }
        return true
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

    /// `frames` with one `releaseFrame` added at `releaseAt`, unless the
    /// stream ended first. One consumer reads every frame, so the release is
    /// ordered with the frames and never races a send. Ending the consumer
    /// cancels the forwarding, which ends `frames` as before.
    static func addingRelease(
        to frames: AsyncThrowingStream<String, Error>, at releaseAt: ContinuousClock.Instant
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let forward = Task {
                do {
                    for try await frame in frames {
                        continuation.yield(frame)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            let release = Task {
                try? await Task.sleep(until: releaseAt, clock: .continuous)
                if !Task.isCancelled {
                    continuation.yield(releaseFrame)
                }
            }
            continuation.onTermination = { _ in
                forward.cancel()
                release.cancel()
            }
        }
    }

    /// One request's heartbeat decisions, in stream order.
    struct Gate: Equatable {
        let holds: Bool
        private(set) var held: String?
        private(set) var released = false

        init(holds: Bool) {
            self.holds = holds
        }

        /// The router's heartbeat frame: the frame to send now, or nil while
        /// it is held.
        mutating func heartbeat(_ frame: String) -> String? {
            guard holds, !released else { return frame }
            held = frame
            return nil
        }

        /// The hold ended: the held heartbeat to send now, or nil when none
        /// is held or output already went out (then it is dropped). A
        /// heartbeat that arrives after this goes out at once.
        mutating func release(outputSent: Bool) -> String? {
            released = true
            defer { held = nil }
            return outputSent ? nil : held
        }
    }
}
