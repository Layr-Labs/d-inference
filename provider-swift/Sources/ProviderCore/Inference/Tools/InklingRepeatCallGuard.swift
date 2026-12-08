// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// Inkling 2 drops a call identical to the call just before it in the same
/// response: the same function name and the same arguments, compared as the
/// parsed JSON values `Inkling2OutputChannels.parseCall` builds. Object keys
/// are unordered at every depth, arrays keep their order, strings compare
/// exactly, and numbers compare as parsed (`JSONValue.from` reads `1.0` as the
/// integer 1, so `1` and `1.0` are the same value; `true` is not `1`). Answer
/// text between the two does not separate them; a different call does (A, B,
/// A keeps all three).
///
/// A dropped call is consumed, as `ParallelToolCallPolicy` consumes the calls
/// after the first: never exposed, validated, indexed or returned. The calls
/// before it leave as they would have, generation continues, and the response
/// finishes as before (`tool_calls` with a kept call). Usage still counts every
/// generated token, the dropped call's included. A tool that is random or not
/// idempotent by design and is called twice in a row with the same arguments
/// loses the second call; one message's identical calls carry no new request
/// under OpenAI's protocol.
///
/// `DARKBLOOM_INKLING_REPEAT_CALL_GUARD`: off unless `1`, `on`, `true` or
/// `yes` (trimmed, any letter case). Read once per process.
enum InklingRepeatCallGuard {
    static let environmentKey = "DARKBLOOM_INKLING_REPEAT_CALL_GUARD"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    private static let logger = ProviderLogger(
        subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "inkling-repeat-call-guard")

    static func isEnabled(_ value: String?) -> Bool {
        guard let word = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["1", "on", "true", "yes"].contains(word)
    }

    /// Whether `call` repeats `previous`: the same name and arguments.
    static func isRepeat(_ call: ToolCall, of previous: ToolCall?) -> Bool {
        guard let previous else { return false }
        return call.function.name == previous.function.name && call.function.arguments == previous.function.arguments
    }

    /// Calls this process dropped so far.
    static var droppedCount: Int { counter.value }

    private static let counter = Counter()

    /// Counts a dropped call and logs one fixed public notice line
    /// (`ProviderOperationalMessage.inklingRepeatCallDropped`): no name, no
    /// arguments, no count. Unified logging keeps notice lines on disk, so the
    /// number of these lines is the discard count; `droppedCount` is this
    /// process's own total.
    static func recordDrop() {
        recordDrop(to: logger)
    }

    static func recordDrop(to logger: ProviderLogger) {
        _ = counter.increment()
        logger.notice(.inklingRepeatCallDropped)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    }
}
