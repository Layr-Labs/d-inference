// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// Inkling 2 ends a response at a call identical to the call just before it: the same function name and the same arguments, compared as the
/// parsed JSON values `Inkling2OutputChannels.parseCall` builds. Object keys
/// are unordered at every depth, arrays keep their order, strings compare
/// exactly, and numbers compare as parsed (`JSONValue.from` reads `1.0` as the
/// integer 1, so `1` and `1.0` are the same value; `true` is not `1`). Answer
/// text between the two does not separate them; a different call does (A, B,
/// A keeps all three).
///
/// The repeated call is consumed, as `ParallelToolCallPolicy` consumes the
/// calls after the first: never exposed, validated, indexed or returned. The
/// response ENDS there: nothing after it is routed, the scheduler stops the row
/// at once, and the bridge reports that stop as a normal `stop`
/// (`EngineV2RequestUsageSignal.stoppedAtRepeat`), so the response finishes
/// with the calls before it (`tool_calls`), never as a cancel, an error or
/// `length`. Usage counts every token generated up to the stop, the repeated
/// call's included. A model that would repeat a call no longer runs on to its
/// token limit. A tool that is random or not idempotent by design and is called
/// twice in a row with the same arguments loses the second call; one message's
/// identical calls carry no new request under OpenAI's protocol.
///
/// `DARKBLOOM_INKLING_REPEAT_CALL_GUARD`: on by default; `0`, `off`, `false`
/// or `no` (trimmed, any letter case) turns it off, and any other value leaves
/// it on (`isEnabledByDefault`). Read once per process; the LaunchAgent
/// forwards it, so the off word reaches the daemon. It acts on Inkling 2 calls
/// only (`NativeToolStreamRouter.routeInkling`): other models are unchanged.
enum InklingRepeatCallGuard {
    static let environmentKey = "DARKBLOOM_INKLING_REPEAT_CALL_GUARD"
    static let enabled = isEnabledByDefault(ProcessInfo.processInfo.environment[environmentKey])

    private static let logger = ProviderLogger(
        subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "inkling-repeat-call-guard")

    /// This guard's switch: on unless an off word.
    static func isEnabledByDefault(_ value: String?) -> Bool {
        guard let word = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return true }
        return !["0", "off", "false", "no"].contains(word)
    }

    /// Off unless an on word: the parse of the switches that stay off by
    /// default (`InklingSameToolGuard`'s grounding and cap).
    static func isEnabled(_ value: String?) -> Bool {
        guard let word = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["1", "on", "true", "yes"].contains(word)
    }

    /// Whether `call` repeats `previous`: the same name and arguments.
    static func isRepeat(_ call: ToolCall, of previous: ToolCall?) -> Bool {
        guard let previous else { return false }
        return call.function.name == previous.function.name && call.function.arguments == previous.function.arguments
    }

    /// Responses this process ended at a repeated call so far.
    static var stoppedCount: Int { counter.value }

    private static let counter = Counter()

    /// Counts a stop and logs one fixed public notice line
    /// (`ProviderOperationalMessage.inklingRepeatCallStopped`): no name, no
    /// arguments, no count. Unified logging keeps notice lines on disk, so the
    /// number of these lines is the stop count; `stoppedCount` is this
    /// process's own total.
    static func recordStop() {
        recordStop(to: logger)
    }

    static func recordStop(to logger: ProviderLogger) {
        _ = counter.increment()
        logger.notice(.inklingRepeatCallStopped)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    }
}
