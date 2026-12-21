// Copyright © 2026 Eigen Labs.

import Foundation

/// An answer the engine cut at its token limit (finish `length`) ends as a
/// normal `length` completion with its usage, instead of a
/// `tool_noncompliance` refusal or a native frame failure. The limit is the
/// request's `max_tokens` (or this Mac's clamp of it), not the model breaking
/// a contract, and a cut answer can never satisfy one; OpenAI-compatible
/// servers end it with `finish_reason: "length"`, and OpenRouter does not
/// count a call cut by the caller's `max_tokens` against the provider.
///
/// What already left stays as generated. A streamed call the end-of-stream
/// flush would complete stays open with the fragments it sent (the provider
/// closes nothing, so a client cannot parse and run a cut call), and the
/// stream finishes `length`; a withheld structured (`response_format`) answer
/// leaves as generated (GLM's normalized when it already holds a whole
/// value); withheld calls are checked one by one and those that fail are
/// dropped rather than refused, as is an unfinished frame. A loop the guard
/// stops, which also ends as `length`, counts as a cut. A call under
/// `tool_choice: none` is the model's and still refused
/// (`parallel_tool_calls: false` already keeps only the first call,
/// `ParallelToolCallPolicy`). A response with
/// calls that were complete before the cut still finishes `tool_calls`, as it
/// does today (`length` where `LengthFinishWithCallsPolicy` applies).
///
/// `DARKBLOOM_LENGTH_FINISH_AT_LIMIT`: unset or any other value keeps it on;
/// `0`, `off`, `false` or `no` restores the refusal. Read once per process.
enum TokenLimitCutPolicy {
    static let environmentKey = "DARKBLOOM_LENGTH_FINISH_AT_LIMIT"

    static let endsAtLength = enabled(environment: ProcessInfo.processInfo.environment)

    static func enabled(environment: [String: String]) -> Bool {
        !ToolOutputLeniencySwitch.isOff(environment[environmentKey])
    }

    /// The cut rule, as OpenRouter's Exacto reads a cut response:
    /// - a cut that leaves a call whose arguments are incomplete (inside a
    ///   parameter or value, or before `</function>`) finishes `length`;
    /// - a cut after a call's `</function>` but before `</tool_call>` leaves a
    ///   complete, usable call: it is returned and the response finishes
    ///   `tool_calls` (the flush completes a call only when its payload closed,
    ///   `NativeToolStreamRouter.flushCompletesWholeCalls`);
    /// - a start tag the cut left partial (`<tool_`) after complete calls opens
    ///   no call: its text is dropped and the response finishes `tool_calls`
    ///   with the complete calls (`NativeToolStreamRouter.droppingPartialStartTag`).
    ///   In an answer that holds no call, such a prefix (`<`, `<tool_c`) is
    ///   the answer's own text and leaves with it.
    ///
    /// A cut inside a call frame that has not finished ends `length` even when
    /// whole calls left before it, whether the frame's fragments left (the
    /// call stays open with them, as above) or not (the frame is dropped,
    /// never shown as text). Before, a frame the cut dropped before any of it
    /// left finished the response `tool_calls`, so a client could not tell a
    /// call was lost. `parallel_tool_calls: false` still keeps only the first
    /// call: a later frame it would drop anyway is not the cut's.
    ///
    /// `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS`: unset or any other value
    /// keeps it on; `0`, `off`, `false` or `no` restores the `tool_calls`
    /// finish and the frame text, a partial start tag's included. Read once
    /// per process; tests set `cutFramesOverride`.
    static let cutFramesEnvironmentKey = "DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS"

    static let cutFramesEndAtLengthInProcess = cutFramesEnabled(environment: ProcessInfo.processInfo.environment)

    static func cutFramesEnabled(environment: [String: String]) -> Bool {
        !ToolOutputLeniencySwitch.isOff(environment[cutFramesEnvironmentKey])
    }

    @TaskLocal static var cutFramesOverride: Bool?

    static var cutFramesEndAtLength: Bool { cutFramesOverride ?? cutFramesEndAtLengthInProcess }
}

/// A response the engine ended at its token limit (finish `length`) finishes
/// `length` even when it holds calls that were complete before the limit,
/// instead of `tool_calls`: the limit ended the turn, not the model. A client
/// told `tool_calls` takes the calls for the model's whole turn and may act
/// on a list the limit cut short; `length` tells it the turn was cut. Beyond
/// `cutFramesEndAtLength` (a cut inside an unfinished frame), this ends
/// `length` what the cut rule returns as `tool_calls`, as OpenRouter's Exacto
/// reads a cut response (a cut after a call's `</function>`; a partial start
/// tag after whole calls), and calls that all closed at the limit, text after
/// them, and a later frame `parallel_tool_calls: false` drops. The calls
/// leave, each checked, as before; a response the limit did not end is
/// unchanged, byte for byte, and a matched stop sequence still finishes
/// `stop`. A loop the guard stops, which the engine also ends `length`,
/// counts the same. The forwarder marks such a response's terminal info as
/// cut (`ServerGenerationInfo.truncatedToolCall`, the SDK's one hook), which
/// keeps the engine's `length` on Chat streams, collected Chat and Responses
/// (then `incomplete`, `max_output_tokens`).
///
/// By default it applies to every Inkling 2 request with declared tools and
/// `tool_choice` `auto` (`appliesByDefault`), whether or not the `auto` tool
/// grammar (`InklingAutoToolGrammar`) holds its calls: with or without it, a
/// client told `tool_calls` may act on a list the limit cut short, and
/// OpenRouter counts a cut call it reads as `tool_calls` against the endpoint.
/// A Gemma 4 such request joins the default with its own switch
/// (`gemmaEnvironmentKey`). Every other request keeps the cut rule's
/// `tool_calls`.
/// `DARKBLOOM_LENGTH_FINISH_WITH_CALLS`: `1`, `on`, `true` or `yes` turns it on
/// for every request, and `0`, `off`, `false` or `no` off for every request
/// (trimmed, any letter case); unset or any other value keeps the default.
/// `DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS`: `1`, `on`, `true` or `yes` adds
/// Gemma 4 to the default; unset or any other value leaves it out, so Gemma 4
/// keeps `tool_calls` and Inkling 2 is unchanged either way. Both read once per
/// process. Not `DARKBLOOM_LENGTH_FINISH_AT_LIMIT`, which keeps a cut answer
/// from becoming a refusal, nor `DARKBLOOM_LENGTH_FINISH_FOR_CUT_CALLS`.
enum LengthFinishWithCallsPolicy {
    static let environmentKey = "DARKBLOOM_LENGTH_FINISH_WITH_CALLS"
    /// Gemma 4's own switch: off unless an on word; tests set `gemmaEnabled`.
    static let gemmaEnvironmentKey = "DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS"
    @TaskLocal static var gemmaEnabled = InklingAutoCallRetry.isEnabled(
        ProcessInfo.processInfo.environment[gemmaEnvironmentKey])

    /// This process's explicit value: true for an on word, false for an off
    /// word, nil when unset or anything else.
    static let processSetting = setting(environment: ProcessInfo.processInfo.environment)

    static func setting(environment: [String: String]) -> Bool? {
        guard let word = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return nil }
        if ["1", "on", "true", "yes"].contains(word) { return true }
        if ["0", "off", "false", "no"].contains(word) { return false }
        return nil
    }

    /// The Gemma 4 types the default covers beside Inkling 2.
    static let gemmaModelTypes: Set<String> = ["gemma4", "gemma4_text"]

    /// Whether the default applies: an Inkling 2 request, or a Gemma 4 one
    /// with `gemma` on, with declared tools and `tool_choice` `auto`, whatever
    /// `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR` says.
    static func appliesByDefault(prepared: ToolChoicePromptPolicy.Prepared, modelType: String?,
                                 gemma: Bool = gemmaEnabled) -> Bool {
        (Inkling2PromptContract.applies(modelType: modelType)
            || (gemma && modelType.map(gemmaModelTypes.contains) == true))
            && prepared.mode == .auto && prepared.tools?.isEmpty == false
    }

    /// Whether a response the limit ended after whole calls keeps `length`:
    /// the explicit value, else whether the default applies to the request.
    static func keepsLength(inklingAutoTools: Bool, setting: Bool? = processSetting) -> Bool {
        setting ?? inklingAutoTools
    }
}

/// A call to a `strict` function of an `auto` request whose client streams
/// leaves as generated, as a non-strict call does, when it fails this
/// provider's own check (schema, a declared name, arguments that parse)
/// after an event of the response has left. By then the client holds part of
/// the answer, so a refusal can only break the stream partway, which
/// OpenRouter counts as a failed response; a returned call is the client's
/// to check, as with any unconstrained server. Before anything left, and for
/// a client that does not stream, the refusal stays: it is a status the
/// router can still fail over on, and OpenRouter does not count it. Forced
/// choices and `parallel_tool_calls: false` keep their checks.
///
/// `DARKBLOOM_STRICT_CALLS_AS_GENERATED`: unset or any other value keeps it
/// on; `0`, `off`, `false` or `no` restores the refusal. Read once per process.
enum StrictToolCallPolicy {
    static let environmentKey = "DARKBLOOM_STRICT_CALLS_AS_GENERATED"

    static let returnsAsGenerated = enabled(environment: ProcessInfo.processInfo.environment)

    static func enabled(environment: [String: String]) -> Bool {
        !ToolOutputLeniencySwitch.isOff(environment[environmentKey])
    }
}

/// A streamed call that fails after its fragments started to leave (its
/// frame does not parse, parses differently from what already left, or is
/// still open when generation stops before the token limit) is refused with
/// its `tool_check`, never closed as a finished call. Its arguments are only
/// the part already sent, so no client can run it: a `tool_calls` finish
/// with arguments that do not parse is what OpenRouter's validator counts
/// against the endpoint (InvalidJson), and the coordinator refuses the next
/// turn whose history carries them (`tool_arguments_not_object`). A refused
/// response is a failed response, which the client can retry. A call the
/// token limit cut still ends `length` (`TokenLimitCutPolicy`), and calls
/// that parse still return as generated.
///
/// `DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS`: unset or any other value keeps it
/// on; `0`, `off`, `false` or `no` restores closing such a call with the
/// arguments it sent (`auto` without `strict`, or `strict` once the response
/// started). Read once per process.
enum FailedStreamedCallPolicy {
    static let environmentKey = "DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS"

    static let refuses = enabled(environment: ProcessInfo.processInfo.environment)

    static func enabled(environment: [String: String]) -> Bool {
        !ToolOutputLeniencySwitch.isOff(environment[environmentKey])
    }
}

/// A Qwen 3.5–3.8 call frame the output ends inside, once its function is
/// named and from a string value or between parameters, is closed when
/// generation ends on its own (not at the token limit) and the call completes
/// and is checked like any other (`QwenOpenCallFrame`). The model ended its
/// turn there: on long forced writes it stops after the last line of the value
/// about 1 time in 10, and the refusal turned a complete call into a failed
/// response. Text that ends inside a tag stays `unterminated`.
///
/// `DARKBLOOM_QWEN_CLOSE_OPEN_CALLS`: unset or any other value keeps it on;
/// `0`, `off`, `false` or `no` refuses such a call as `unterminated`, as
/// before. Read once per process.
enum QwenOpenCallClosurePolicy {
    static let environmentKey = "DARKBLOOM_QWEN_CLOSE_OPEN_CALLS"

    static let closes = enabled(environment: ProcessInfo.processInfo.environment)

    static func enabled(environment: [String: String]) -> Bool {
        !ToolOutputLeniencySwitch.isOff(environment[environmentKey])
    }
}

/// The off words of the tool-output switches, trimmed and in any case: `0`,
/// `off`, `false`, `no`. Unset or anything else is on.
enum ToolOutputLeniencySwitch {
    static func isOff(_ raw: String?) -> Bool {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["0", "off", "false", "no"].contains(value)
    }
}
