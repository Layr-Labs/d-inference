// A local request's response head (a streamed one's, and the owner's) waits for the engine to admit the request.

import Foundation
import MLXLMCommon

/// Whether a local request's head waits for engine admission (`EngineV2Bridge.holdHeadUntilAdmitted`).
/// `LocalChatUploadResponder` turns it off for a raw-body owner's request whose logprobs ride a side channel: that
/// channel is spliced into frames as the stream is read, so a stream read only after its tokens were buffered would
/// carry entries for tokens it shouldn't.
enum LocalHeadHold {
    @TaskLocal static var enabled = true
}

/// `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE`: on unless `0`, `off`, `false` or `no` (any case). A held head's wait between
/// looks also ends when the bridge records the request's first token or its end (`wakeHeadHold`), so the head goes out
/// with the first token instead of at the hold's next look.
///
/// Without the wake: the looks double from 1 ms up to `queuePollInterval` and read the engine's published waiting count, which flips
/// only after the step that admits the request has been launched. So a request whose admitting step publishes after
/// the 31 ms look is released at the 63 ms one (the 127 ms one past that, and so on), with every token produced
/// meanwhile in one burst: on sd2 the local API's first content arrived at ~49, ~83, ~150 or ~283 ms, by look.
/// The wake ends that wait at the first token. Same tokens; a request the engine ends before admitting it still gets
/// the memory 503 before any header. Every model on this Mac's local API; coordinator requests hold no head.
enum LocalHeadHoldWake {
    static let environmentKey = "DARKBLOOM_LOCAL_HEAD_HOLD_WAKE"
    private static let offWords: Set<String> = ["0", "off", "false", "no"]

    static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[environmentKey] else { return true }
        return !offWords.contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

extension EngineV2Bridge {
    /// A held head (`heldHeads`): the request still waits for the engine to admit it, or the engine ended it before
    /// admitting it for this Mac's memory.
    enum HeldHead {
        case waiting
        case refused(String)
    }

    /// Holds a local request (`submitTokenized`: a streamed one, and the owner's whether streamed or not) until the
    /// engine admits it: until it no longer waits in the engine's queue (`queueState(of:)`, the same inference me first
    /// uses), its first token, or its end. Its response head goes out only after this returns.
    /// - If the engine ended it before admitting it for this Mac's memory, at its 120 s admission lease or after a full
    ///   paged pool's requeues (`recordHeadHoldRefusal`), this throws `tokenBudgetExhausted`: the owner's request waits
    ///   and is submitted again (`submittingOwnerRequest`); the local API answers any other, and the owner's past its
    ///   wait, with the memory 503 before any SSE header. Any other end returns, and the stream carries it as before.
    /// - The held head never outlives the admission lease: a request the engine never admits ends when its lease runs
    ///   out, and the hold with it. One that reads as waiting after its admission (an older request preempted to the
    ///   front of the queue) is held until its first token.
    /// - Still waiting in the queue at `waitEnd` (the owner's request's own bound), the request leaves the engine's
    ///   queue and this throws the busy refusal (`OwnerMemoryWait.busyRefusal`).
    /// - A client that leaves during the hold cancels the request.
    /// - The first look is at once, the next `headHoldFirstRecheck` later, and the wait doubles up to
    ///   `queuePollInterval`. The engine counts a request as waiting from its submit until the step that admits it
    ///   publishes, so the first look always reads waiting; a request the engine admits at its next step gets its
    ///   head a few milliseconds after its submit, and a queued one is looked at every `queuePollInterval`. Nothing
    ///   runs per token.
    func holdHeadUntilAdmitted(id: String, until waitEnd: ContinuousClock.Instant? = nil) async throws {
        defer { heldHeads.removeValue(forKey: id) }
        var wait = min(Self.headHoldFirstRecheck, queuePollInterval)
        while true {
            if case .refused(let message)? = heldHeads[id] {
                throw MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(message)
            }
            guard let queue = queueState(of: id), queue.waiting else { return }
            let remaining = waitEnd.map { ContinuousClock.now.duration(to: $0) }
            if let remaining, remaining <= .zero {
                cancel(requestId: id)
                throw MultiModelBatchSchedulerEngineError.tokenBudgetExhausted(OwnerMemoryWait.busyRefusal)
            }
            do {
                if headHoldWakes {
                    try await sleepOrWakeHeadHold(id: id, for: min(wait, remaining ?? wait))
                } else {
                    try await Task.sleep(for: min(wait, remaining ?? wait))
                }
            } catch {
                cancel(requestId: id)
                throw error
            }
            wait = min(wait * 2, queuePollInterval)
        }
    }

    /// The hold's wait between looks under `LocalHeadHoldWake`: `duration`, or until `wakeHeadHold(id:)`. Throws
    /// `CancellationError` when the task is cancelled, as `Task.sleep` does.
    private func sleepOrWakeHeadHold(id: String, for duration: Duration) async throws {
        let timer = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            await self?.wakeHeadHold(id: id)
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                headHoldWakers.removeValue(forKey: id)?.resume()
                headHoldWakers[id] = continuation
            }
        } onCancel: {
            Task { [weak self] in await self?.wakeHeadHold(id: id) }
        }
        try Task.checkCancellation()
    }

    /// Ends a held head's wait between looks now: its first token or its end was recorded (or its timer ran out),
    /// so the hold looks again at once. No-op when nothing waits.
    func wakeHeadHold(id: String) {
        headHoldWakers.removeValue(forKey: id)?.resume()
    }

    func setHeadHoldWakeForTesting(_ wakes: Bool) {
        headHoldWakes = wakes
    }

    /// The hold's first wait after its first look: an idle engine steps within a millisecond (EngineV2's idle
    /// recheck), and a busy one at its next step.
    static let headHoldFirstRecheck: Duration = .milliseconds(1)

    /// The pump's terminal for a request whose head is held: an end before admission for this Mac's memory becomes
    /// the hold's refusal. Called in the actor turn that records the terminal, so the hold finds the refusal no later
    /// than it finds the request gone. Once per request, at its terminal. A KV end with no other request on the slot
    /// (the bridge's own view, which counts neither this request nor the engine's published gauges' lag) is one
    /// nothing could free memory for (a lone row whose step can't reserve its scratch): the request can never fit, and
    /// is refused as larger than the slot holds idle instead of waiting.
    func recordHeadHoldRefusal(id: String, reason: CBv2FinishReason) {
        guard heldHeads[id] != nil else { return }
        // After any refusal below is recorded, so the woken hold finds it.
        defer { wakeHeadHold(id: id) }
        switch reason {
        case .terminal(cause: .admissionTimeout, _):
            heldHeads[id] = .refused(Self.headHoldLeaseExpired)
        case .error(let message) where message.hasPrefix(CBv2KVError.capacityExhaustedFinishPrefix):
            let othersOnSlot = active.keys.contains { $0 != id }
            heldHeads[id] = .refused(othersOnSlot ? Self.headHoldKVExhausted : OwnerMemoryWait.exceedsIdleRefusal)
        default:
            return
        }
    }

    /// A held head's refusals: the engine queued the request, then ended it before admitting it. The owner's memory
    /// wait reads them as busy and submits the request again (`ownerMemoryRefusal`).
    static let headHoldLeaseExpired =
        "token_budget_exhausted: the engine couldn't admit the request within its admission lease"
    static let headHoldKVExhausted = "token_budget_exhausted: KV capacity exhausted after requeues"
}
