// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

private typealias Value = MLXLMCommon.JSONValue

/// The schema guard refuses a call before `ToolConstraintValidation` sees it,
/// so the guard itself tells a first attempt's row why: that decides which of
/// Gemma 4's opt-in same-Mac retries, if any, serves the request.
@Suite("Gemma refusal notes under the schema guard", .serialized)
struct GemmaGuardRefusalNoteTests {
    private static let tools = #"[{"type":"function","function":{"name":"send","parameters":{"type":"object","properties":{"#
        + #""to":{"type":"string","format":"email"},"ref":{"type":"string","pattern":"^[A-Z]{3}-[0-9]+$"},"#
        + #""count":{"type":"integer"}},"required":["to"],"additionalProperties":false}}},"#
        + #"{"type":"function","function":{"name":"list","parameters":{"type":"object","properties":{}}}}]"#

    private static func prepared(_ row: InklingAutoCallRetry.Row?) throws -> ToolChoicePromptPolicy.Prepared {
        let inbound = try ProviderLoop.decodeInboundChatRequest(Data(
            (#"{"model":"gemma-4-26b-qat-4bit","messages":[{"role":"user","content":"go"}],"tools":"# + tools + "}").utf8))
        return try MultiModelBatchSchedulerEngine.servingToolPolicy(
            inbound.request, modelType: "gemma4", controls: inbound.extensions.templateControls,
            allowInternalSchemaMetadata: true, glm5PairPostValidation: false, attempt: row.map { .first($0) })
    }

    private static func admittedRow() -> InklingAutoCallRetry.Row {
        let row = InklingAutoCallRetry.Row()
        row.allowResample()
        row.allowChosenToolRetry()
        return row
    }

    private static func send(_ arguments: [String: Value]) -> ToolCall {
        ToolCall(function: .init(name: "send", arguments: arguments))
    }

    /// Refused by the guard, then what the row was told.
    private static func refuse(
        _ calls: [ToolCall], row: InklingAutoCallRetry.Row, started: Bool = false, truncated: Bool = false
    ) throws -> (resamples: Bool, chosen: String?) {
        let prepared = try prepared(row)
        let settled = try? ToolCallSchemaGuard.$enabled.withValue(true) {
            try ToolCallSchemaGuard.settle(calls, prepared: prepared, modelID: "refusal-notes", modelType: "gemma4",
                                           responseStarted: started, truncated: truncated)
        }
        #expect(started ? settled?.isEmpty == true : settled == nil, "the call never leaves")
        return (row.resamplesRefusal, row.chosenToolRefusal)
    }

    private static let badEmail: [String: Value] = ["to": .string("not-an-address")]

    @Test func aFormatOrPatternAloneAsksForTheResample() throws {
        for arguments in [Self.badEmail, ["to": .string("a@example.com"), "ref": .string("abc")],
                          // Repaired beside the miss: the format is still the only refusal.
                          ["to": .string("not-an-address"), "count": .string("3")]] as [[String: Value]] {
            let told = try Self.refuse([Self.send(arguments)], row: Self.admittedRow())
            #expect(told.resamples && told.chosen == nil, "\(arguments)")
        }
        let both = try Self.refuse([Self.send(["to": .string("a@example.com")]), Self.send(Self.badEmail)], row: Self.admittedRow())
        #expect(both.resamples && both.chosen == nil)
    }

    @Test func anyOtherMissNamesTheOneFunctionChosen() throws {
        for arguments in [[:], ["to": .int(3)], ["to": .string("a@example.com"), "count": .string("many")],
                          // A format miss beside another one is not a format miss alone.
                          ["to": .string("not-an-address"), "count": .string("many")]] as [[String: Value]] {
            let told = try Self.refuse([Self.send(arguments)], row: Self.admittedRow())
            #expect(!told.resamples && told.chosen == "send", "\(arguments)")
        }
        // Two calls, or a function the request did not declare, choose none.
        let two = try Self.refuse([Self.send([:]), Self.send([:])], row: Self.admittedRow())
        #expect(!two.resamples && two.chosen == nil)
        let undeclared = try Self.refuse([ToolCall(function: .init(name: "drop", arguments: [:]))], row: Self.admittedRow())
        #expect(!undeclared.resamples && undeclared.chosen == nil)
    }

    /// Nothing is noted once output left, for an attempt the token limit
    /// ended, or for a row neither retry admitted.
    @Test func otherRefusalsLeaveNoNote() throws {
        let started = try Self.refuse([Self.send(Self.badEmail)], row: Self.admittedRow(), started: true)
        #expect(!started.resamples && started.chosen == nil)
        let truncated = try Self.refuse([Self.send(Self.badEmail)], row: Self.admittedRow(), truncated: true)
        #expect(!truncated.resamples && truncated.chosen == nil)
        let plain = InklingAutoCallRetry.Row()
        let told = try Self.refuse([Self.send([:])], row: plain)
        plain.allowResample()
        plain.allowChosenToolRetry()
        #expect(!told.resamples && !plain.resamplesRefusal && plain.chosenToolRefusal == nil)
    }

    /// A later check starts from nothing: its own refusal decides, and calls
    /// that pass leave no note.
    @Test func eachCheckDecidesAfresh() throws {
        let row = Self.admittedRow()
        #expect(try Self.refuse([Self.send(Self.badEmail)], row: row).resamples)
        let second = try Self.refuse([Self.send([:])], row: row)
        #expect(!second.resamples && second.chosen == "send")
        let prepared = try Self.prepared(row)
        let valid = Self.send(["to": .string("a@example.com")])
        try ToolCallSchemaGuard.$enabled.withValue(true) {
            let settled = try ToolCallSchemaGuard.settle([valid], prepared: prepared, modelID: "refusal-notes",
                                                         modelType: "gemma4", responseStarted: false)
            #expect(settled == [valid])
        }
        #expect(!row.resamplesRefusal && row.chosenToolRefusal == nil)
    }

    /// Finding the reason counts no second refusal.
    @Test func oneRefusalIsCountedOnce() throws {
        let key = ToolCallSchemaCounters.Key(model: "refusal-notes", cause: .format, action: .refused)
        let before = ToolCallSchemaCounters.shared.snapshot[key] ?? 0
        _ = try Self.refuse([Self.send(Self.badEmail)], row: Self.admittedRow())
        #expect(ToolCallSchemaCounters.shared.snapshot[key] == before + 1)
    }
}
