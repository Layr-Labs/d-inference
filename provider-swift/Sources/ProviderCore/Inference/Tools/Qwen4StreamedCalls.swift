// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer

/// One Qwen4 response's `auto` calls while they leave as fragments.
///
/// What left cannot be taken back, so a call streams only when its tool is
/// covered (`Qwen4StreamedCallCoverage`) and the frame the parser opened is
/// the one the grammar is holding at that point of the text
/// (`QwenStrictToolReplay`). Any other call leaves whole once checked, as
/// before. The end of a streamed call is held until the whole call passes: its
/// bytes are the ones the complete-call path would have sent, and
/// `ToolCallSchemaGuard` accepts it as it is. A call that cannot pass is never
/// closed: the response fails, so no client reads it as finished.
final class Qwen4StreamedCalls: @unchecked Sendable {
    private let covered: Set<[UInt8]>
    private let model: String?
    private let counters: Qwen4StreamedCallCounters
    /// The parser's handler asks from inside the response's own task; the lock
    /// is for the closure's `Sendable` contract.
    private let lock = NSLock()
    private var replay: QwenStrictToolReplay
    /// Grammar calls already matched to a frame, or passed over.
    private var matchedCalls = 0
    /// Grammar calls opened before the text being read now, whose frame closed
    /// before it too.
    private var closedBefore = 0
    /// The arguments of the open streamed call that left; nil without one.
    private var sent: String?
    /// Calls complete here whose last events have not left yet.
    private var completed: [(outcome: Qwen4StreamedCallCounters.Outcome, reason: Qwen4StreamedCallCounters.Reason)] = []
    private var heldReason = Qwen4StreamedCallCounters.Reason.schema

    init(covered: Set<String>, replay: QwenStrictToolReplay, model: String?,
         counters: Qwen4StreamedCallCounters) {
        self.covered = Set(covered.map { Array($0.utf8) })
        self.replay = replay
        self.model = model
        self.counters = counters
    }

    // MARK: - Reading

    /// The next piece of `text` to route (`QwenStrictToolReplay.read`): at most
    /// one of the grammar's calls is new to the parser in it.
    func read(_ text: inout Substring) -> String {
        lock.withLock {
            closedBefore = replay.hasOpenCall ? replay.openedCalls - 1 : replay.openedCalls
            return replay.read(&text)
        }
    }

    /// Whether the call the parser just named may leave while it is generated.
    func admits(name: String) -> Bool {
        lock.withLock {
            let bytes = Array(name.utf8)
            // The frame is the grammar's when exactly one of its calls is new,
            // it was open in the text just read, and it has this very name.
            let isHeldFrame = replay.agrees && replay.openedCalls == matchedCalls + 1
                && replay.openedCalls > closedBefore && replay.lastName == bytes
            matchedCalls = replay.openedCalls
            guard isHeldFrame else {
                heldReason = .frame
                return false
            }
            guard covered.contains(bytes) else {
                heldReason = .schema
                return false
            }
            return true
        }
    }

    // MARK: - One streamed call

    func start() { lock.withLock { sent = "" } }

    /// Before `fragment` leaves.
    func append(_ fragment: String) throws {
        let agrees = lock.withLock {
            sent? += fragment
            return replay.agrees
        }
        guard agrees else { throw failure(.frame) }
    }

    /// The parser closed the open call: its own text must have. A frame closed
    /// for the model where generation stopped (`QwenOpenCallClosurePolicy`) is
    /// not the call it would have written, whatever its arguments look like.
    func requireWholeCall() throws {
        let (isWhole, agrees) = lock.withLock { (replay.lastCallIsWhole, replay.agrees) }
        guard isWhole else { throw agrees ? parseFailure(.unterminated) : failure(.frame) }
    }

    /// Before the end of `call` leaves: the whole call, checked.
    func finish(_ call: ToolCall, remainder: String, prepared: ToolChoicePromptPolicy.Prepared) throws {
        let arguments = lock.withLock { (sent ?? "") + remainder }
        guard let held = try? call.function.encodedArguments(using: .openAIServer), held == Data(arguments.utf8)
        else { throw failure(.diverged) }
        guard case .pass = ToolCallSchemaGuard.check(call, prepared: prepared, modelType: prepared.guardModelType)
        else { throw failure(.schema) }
        lock.withLock {
            sent = nil
            completed.append((.streamed, .none))
        }
    }

    /// The open call failed: counted, and never closed.
    func failure(_ reason: Qwen4StreamedCallCounters.Reason) -> Error {
        lock.withLock { sent = nil }
        counters.record(model: model, outcome: .failed, reason: reason)
        return MultiModelBatchSchedulerEngineError.toolChoiceViolation(
            reason == .schema ? ToolNoncomplianceCheck.schemaViolation
                : ToolNoncomplianceCheck.streamedCallViolation(.diverged))
    }

    /// The parser could not finish the open call.
    func parseFailure(_ parse: ToolCallStreamFailure) -> Error {
        switch parse {
        case .diverged: return failure(.diverged)
        case .malformed: _ = failure(.unparsed)
        // The grammar lets no answer end inside a call, so generation was
        // stopped from outside: a cancel, or an engine that went away.
        case .unterminated: end(Task.isCancelled ? .cancelled : .interrupted)
        }
        return MultiModelBatchSchedulerEngineError.toolChoiceViolation(
            ToolNoncomplianceCheck.streamedCallViolation(parse))
    }

    /// A call that did not stream is complete, checked and about to leave whole.
    func holdWhole() { lock.withLock { completed.append((.held, heldReason)) } }

    /// The events routed so far have left.
    func delivered() {
        let left = lock.withLock {
            defer { completed = [] }
            return completed
        }
        for call in left { counters.record(model: model, outcome: call.outcome, reason: call.reason) }
    }

    /// The response ended: a streamed call still open, or whose end never left,
    /// was cut by the token limit, by a cancel, or by a failure.
    func end(_ outcome: Qwen4StreamedCallCounters.Outcome) {
        let open = lock.withLock {
            defer { (sent, completed) = (nil, []) }
            return completed.filter { $0.outcome == .streamed }.count + (sent == nil ? 0 : 1)
        }
        for _ in 0..<open { counters.record(model: model, outcome: outcome, reason: .none) }
    }
}

/// Process-wide counts of Qwen4 calls streamed, held (and why), and left open
/// after they started. Counts only, never a call's content. Rendered on the
/// local `/metrics`.
final class Qwen4StreamedCallCounters: @unchecked Sendable {
    static let shared = Qwen4StreamedCallCounters()

    enum Outcome: String, Sendable {
        /// Left as fragments, complete and checked.
        case streamed
        /// Left whole, for `Reason`.
        case held
        /// Failed after it started, for `Reason`.
        case failed
        /// Left open when the token limit cut the response (`length`).
        case cut
        /// Left open when the request was cancelled.
        case cancelled
        /// Left open when the engine or the request failed.
        case interrupted
    }

    enum Reason: String, Sendable {
        case none
        /// `DARKBLOOM_QWEN4_STREAM_TOOL_CALLS`, or a switch it needs, is off.
        case switchedOff = "switched_off"
        case clientDoesNotStream = "client_does_not_stream"
        case forcedChoice = "forced_choice"
        /// The caller's own declarations did not arrive.
        case noDeclarations = "no_declarations"
        case clientStops = "client_stops"
        case shortOutputLimit = "short_output_limit"
        /// No call grammar ran.
        case noGrammar = "no_grammar"
        /// The tool is outside the covered schemas; a streamed call that broke
        /// its schema.
        case schema
        /// The parser's frame was not the grammar's.
        case frame
        /// The finished call differs from what was streamed.
        case diverged
        /// The finished frame did not parse.
        case unparsed
    }

    struct Key: Hashable, Sendable {
        let model: String
        let outcome: Outcome
        let reason: Reason
    }

    private let lock = NSLock()
    private var counts: [Key: UInt64] = [:]
    /// Bounded: a model id beyond this many distinct ones counts as `other`.
    private static let maximumModels = 16

    func record(model: String?, outcome: Outcome, reason: Reason) {
        let name = lock.withLock { () -> String in
            var name = model ?? "unknown"
            let models = Set(counts.keys.map(\.model))
            if !models.contains(name), models.count >= Self.maximumModels { name = "other" }
            counts[Key(model: name, outcome: outcome, reason: reason), default: 0] &+= 1
            return name
        }
        TelemetryClient.shared.emit(TelemetryEvent(
            source: .provider, severity: outcome == .failed ? .warn : .info, kind: .engineHealth,
            message: "engine_v2: qwen4 tool call"
        ).withFields([
            "component": .string("engine"),
            "operation": .string("qwen4_tool_call_\(outcome.rawValue)"),
            "model": .string(name),
            "reason": .string(reason.rawValue),
        ]))
    }

    var snapshot: [Key: UInt64] { lock.withLock { counts } }

    var prometheusMetrics: String {
        var out = "# HELP darkbloom_qwen4_tool_calls_total Qwen4 tool calls by how they left: streamed, held whole"
            + " (and why), or left open after they started.\n"
            + "# TYPE darkbloom_qwen4_tool_calls_total counter\n"
        for (key, value) in snapshot.sorted(by: {
            ($0.key.model, $0.key.outcome.rawValue, $0.key.reason.rawValue)
                < ($1.key.model, $1.key.outcome.rawValue, $1.key.reason.rawValue)
        }) {
            let model = key.model.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            out += "darkbloom_qwen4_tool_calls_total{model=\"\(model)\",outcome=\"\(key.outcome.rawValue)\","
                + "reason=\"\(key.reason.rawValue)\"} \(value)\n"
        }
        return out
    }
}
