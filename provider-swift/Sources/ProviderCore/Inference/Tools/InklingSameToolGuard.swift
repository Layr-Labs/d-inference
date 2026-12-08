// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer

/// Inkling 2's same-tool rules end a response at a call, on the repeat-call
/// guard's stop path (`InklingRepeatCallGuard`): the call is consumed (never
/// exposed, validated, indexed or returned), nothing after it is routed, the
/// scheduler stops the row, and the response finishes as a normal `stop` with
/// the calls before it (`tool_calls`). A run is the calls a response made one
/// after another to one function, as the router reads them: answer text
/// between them does not end it, a call to another function does.
///
/// - Grounding (`DARKBLOOM_INKLING_SAME_TOOL_GROUNDING`): from the 4th call of
///   a run, the first call whose arguments hold a string value and none of
///   whose string values occurs in the conversation's text. The text is every
///   message's text, earlier tool results included; it and each value compare
///   in lower case, each run of whitespace as one space, trimmed, code point
///   by code point. A call whose arguments hold only numbers, booleans or
///   nulls is never stopped. A value the conversation spells otherwise ("NYC"
///   for "New York") is not grounded.
/// - The cap (`DARKBLOOM_INKLING_SAME_TOOL_CAP`): the 11th call of a run. It
///   is checked first.
///
/// Both use the A/B kit's predicates (`orrule.v1d`: `conversation_text`,
/// `grounded`, `shadow_stops`), so the kit's shadow counts on every arm are
/// these rules' stops. Each stop logs one fixed public notice line with its
/// reason word: nothing of the call, no count. Each switch is off unless `1`,
/// `on`, `true` or `yes` (trimmed, any letter case), read once per process.
enum InklingSameToolGuard {
    static let groundingEnvironmentKey = "DARKBLOOM_INKLING_SAME_TOOL_GROUNDING"
    static let capEnvironmentKey = "DARKBLOOM_INKLING_SAME_TOOL_CAP"
    static let groundingEnabled = InklingRepeatCallGuard.isEnabled(
        ProcessInfo.processInfo.environment[groundingEnvironmentKey])
    static let capEnabled = InklingRepeatCallGuard.isEnabled(ProcessInfo.processInfo.environment[capEnvironmentKey])

    /// Grounding checks a run's calls after this many.
    static let groundedRun = 3
    /// A run's longest under the cap.
    static let cap = 10

    enum Stop: Equatable, Sendable {
        case ungrounded
        case cap

        var message: ProviderOperationalMessage {
            switch self {
            case .ungrounded: .inklingSameToolUngroundedStopped
            case .cap: .inklingSameToolCapStopped
            }
        }
    }

    /// The rule that ends the response at `call`, if any. `run` is the call's
    /// place in its run (1 when the call before called another function, or
    /// none); `text` is `conversationText` of the request's messages.
    static func stop(_ call: ToolCall, run: Int, text: String, grounding: Bool, capping: Bool) -> Stop? {
        if capping, run > cap { return .cap }
        if grounding, run > groundedRun, !isGrounded(call.function.arguments, in: text) { return .ungrounded }
        return nil
    }

    /// Every message's text, earlier tool results included, as `normalized`.
    static func conversationText(_ messages: [OpenAIChatMessage]) -> String {
        var parts: [String] = []
        for message in messages {
            if case .text(let text) = message.content {
                parts.append(text)
            } else if case .parts(let content) = message.content {
                parts += content.compactMap { if case .text(let text) = $0 { text } else { nil } }
            }
        }
        return normalized(parts.joined(separator: "\n"))
    }

    /// Each run of whitespace as one space, trimmed, then lower case, as the
    /// kit's Python reads it: whitespace is Unicode's with the four information
    /// separators (U+001C to U+001F), and each code point takes its full
    /// lowercase mapping, a capital sigma its final form at a word's end.
    static func normalized(_ string: String) -> String {
        var collapsed: [Unicode.Scalar] = []
        var space = false
        for scalar in string.unicodeScalars {
            if scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value) {
                space = !collapsed.isEmpty
            } else {
                if space { collapsed.append(" ") }
                space = false
                collapsed.append(scalar)
            }
        }
        var lowered = String.UnicodeScalarView()
        for (index, scalar) in collapsed.enumerated() {
            if scalar == "\u{03A3}" {
                lowered.append(isFinalSigma(at: index, in: collapsed) ? "\u{03C2}" : "\u{03C3}")
            } else {
                lowered.append(contentsOf: scalar.properties.lowercaseMapping.unicodeScalars)
            }
        }
        return String(lowered)
    }

    /// Unicode's Final_Sigma context: a cased letter before the sigma and none
    /// after it, case-ignorable ones skipped on both sides.
    private static func isFinalSigma(at index: Int, in scalars: [Unicode.Scalar]) -> Bool {
        guard let before = scalars[..<index].last(where: { !$0.properties.isCaseIgnorable }),
              before.properties.isCased
        else { return false }
        guard let after = scalars[(index + 1)...].first(where: { !$0.properties.isCaseIgnorable }) else { return true }
        return !after.properties.isCased
    }

    /// True when the arguments hold no string value, or when one of them,
    /// `normalized` and not empty, occurs in `text`. The arguments are the
    /// SDK's (`ToolCall.Function.arguments`), so the type is named in full:
    /// in this module a bare `JSONValue` is ProviderCore's own wire type.
    static func isGrounded(_ arguments: [String: MLXLMCommon.JSONValue], in text: String) -> Bool {
        var strings: [String] = []
        collectStrings(.object(arguments), into: &strings)
        let values = strings.map(normalized).filter { !$0.isEmpty }
        return values.isEmpty || values.contains { text.range(of: $0, options: .literal) != nil }
    }

    private static func collectStrings(_ value: MLXLMCommon.JSONValue, into strings: inout [String]) {
        switch value {
        case .string(let string): strings.append(string)
        case .array(let items): for item in items { collectStrings(item, into: &strings) }
        case .object(let fields): for field in fields.values { collectStrings(field, into: &strings) }
        case .null, .bool, .int, .double: break
        }
    }

    private static let logger = ProviderLogger(
        subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "inkling-same-tool-guard")

    /// Responses this process ended under a same-tool rule so far.
    static var stoppedCount: Int { counter.value }

    private static let counter = Counter()

    /// Counts a stop and logs its fixed public notice line.
    static func recordStop(_ stop: Stop) {
        recordStop(stop, to: logger)
    }

    static func recordStop(_ stop: Stop, to logger: ProviderLogger) {
        _ = counter.increment()
        logger.notice(stop.message)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    }
}
