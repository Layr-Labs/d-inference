// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Gemma quoted numeric argument conformance")
struct GemmaQuotedArgumentConformanceTests {
    private let enabled = ProcessInfo.processInfo.environment["DARKBLOOM_GEMMA_SCHEMA_COERCION"] == "1"

    @Test("strict validation sees the completed numeric conversion", .toolCallSchemaGuardOff, arguments: [false, true])
    func validatesCompletedCall(stream: Bool) throws {
        let (prepared, handler) = try setup(schema: #"{"type":"integer"}"#, stream: stream)
        let frame = #"<|tool_call>call:count_items{count:<|"|>3<|"|>}<tool_call|>"#
        func streamedCalls() throws -> [ToolCall] {
            var router = NativeToolStreamRouter(handler: handler, requiresToolCall: false, nativePrefix: nil,
                streamedCalls: prepared)
            var events: [MLXServerGenerationEvent] = []
            for character in frame { events += try router.process(String(character)) }
            events += try router.finishText()
            events += try router.finishToolCalls(truncated: false)
            let deltas = events.compactMap { if case .toolCallDelta(let delta) = $0 { delta } else { nil } }
            let completed = try #require(deltas.last?.completed)
            let json = Data(deltas.map(\.arguments).joined().utf8)
            #expect(try JSONDecoder().decode([String: MLXLMCommon.JSONValue].self, from: json)
                == completed.function.arguments)
            return router.completedToolCalls
        }
        if stream && !enabled {
            #expect(throws: MultiModelBatchSchedulerEngineError.toolChoiceViolation(ToolNoncomplianceCheck.schemaViolation)) {
                _ = try streamedCalls()
            }
            return
        }
        let calls: [ToolCall]
        if stream {
            calls = try streamedCalls()
        } else {
            _ = handler.processChunk(frame)
            calls = handler.finish()
        }
        #expect(calls.count == 1)
        #expect(calls.first?.function.arguments["count"] == (enabled ? .int(3) : .string("3")))
        if enabled {
            try ToolConstraintValidation.validate(calls, prepared: prepared)
        } else {
            #expect(throws: MultiModelBatchSchedulerEngineError.toolChoiceViolation(ToolNoncomplianceCheck.schemaViolation)) {
                try ToolConstraintValidation.validate(calls, prepared: prepared)
            }
        }
    }

    private static let stringUnions = [
        #"{"anyOf":[{"type":"integer"},{"type":"string"}]}"#,
        #"{"anyOf":[{"type":"string"},{"type":"integer"}]}"#,
        #"{"type":["integer","string"]}"#,
        #"{"type":["string","integer"]}"#,
        #"{"anyOf":[{"type":["integer","string"]},{"type":"null"}]}"#,
        #"{"allOf":[{"anyOf":[{"type":"integer"},{"type":"string"}]}]}"#,
    ]

    @Test("render types do not erase caller-admitted strings", .toolCallSchemaGuardOff, arguments: [false, true])
    func unionStrings(stream: Bool) throws {
        for schema in Self.stringUnions {
            let (prepared, handler) = try setup(schema: schema, stream: stream)
            let frame = #"<|tool_call>call:count_items{count:<|"|>003<|"|>}<tool_call|>"#
            let calls: [ToolCall]
            if stream {
                var router = NativeToolStreamRouter(handler: handler, requiresToolCall: false, nativePrefix: nil,
                    streamedCalls: prepared)
                for character in frame { _ = try router.process(String(character)) }
                _ = try router.finishText()
                _ = try router.finishToolCalls(truncated: false)
                calls = router.completedToolCalls
            } else {
                _ = handler.processChunk(frame)
                calls = handler.finish()
            }
            #expect(calls.count == 1)
            #expect(calls.first?.function.arguments["count"] == .string("003"))
            try ToolConstraintValidation.validate(calls, prepared: prepared)
        }
    }

    @Test("invalid numeric text fails before completed-call exposure", .toolCallSchemaGuardOff)
    func rejectsFractionBeforeResponseStarts() throws {
        let (prepared, handler) = try setup(schema: #"{"type":"integer"}"#, stream: true)
        var router = NativeToolStreamRouter(handler: handler, requiresToolCall: false, nativePrefix: nil,
            streamedCalls: prepared)
        // Deliberately leave responseStarted false: post-start leniency is a separate policy.
        let before = try router.process(#"<|tool_call>call:count_items{count:<|"|>3.5<|"|>}"#)
        for event in before {
            if case .toolCallDelta(let delta) = event {
                #expect(delta.completed == nil)
                if enabled { #expect(delta.arguments.isEmpty) }
            }
        }
        #expect(throws: MultiModelBatchSchedulerEngineError.toolChoiceViolation(ToolNoncomplianceCheck.schemaViolation)) {
            _ = try router.process("<tool_call|>")
        }
        #expect(router.completedToolCalls.isEmpty)
    }

    @Test func guardedCallSettlesQuotedIntegers() throws {
        try ToolCallSchemaGuard.$enabled.withValue(true) {
            let integer = #"{"type":"integer"}"#
            let repaired = try withheldCall("3", schema: integer)
            #expect(repaired.function.arguments["count"] == .int(3))
            for schema in Self.stringUnions {
                let admitted = try withheldCall("003", schema: schema)
                #expect(admitted.function.arguments["count"] == .string("003"))
            }
            #expect(throws: MultiModelBatchSchedulerEngineError.toolChoiceViolation(ToolNoncomplianceCheck.schemaViolation)) {
                _ = try withheldCall("3.5", schema: integer)
            }
        }
    }

    /// A streaming client still receives no call fragments before the scheduler
    /// settles the whole auto call against the caller's declaration.
    private func withheldCall(_ text: String, schema: String) throws -> ToolCall {
        let (prepared, handler) = try setup(schema: schema, stream: true)
        var router = NativeToolStreamRouter(handler: handler, requiresToolCall: false, nativePrefix: nil,
            streamedCalls: prepared)
        #expect(!router.streamsToolCalls)
        let frame = #"<|tool_call>call:count_items{count:<|"|>\#(text)<|"|>}<tool_call|>"#
        for character in frame {
            let events = try router.process(String(character))
            #expect(events.isEmpty)
        }
        let flush = try router.finishText()
        #expect(flush.isEmpty)
        let finished = try router.finishCompleteCalls(truncated: false)
        try #require(finished.calls.count == 1)
        var calls = try ToolCallSchemaGuard.settle(finished.calls, prepared: prepared,
            modelID: "gemma-4-26b-qat-4bit", modelType: "gemma4", responseStarted: router.responseStarted)
        try ToolConstraintValidation.validateWithheld(&calls, prepared: prepared, cutAtLimit: false,
            responseStarted: router.responseStarted)
        #expect(calls.count == 1)
        return try #require(calls.first)
    }

    private func setup(schema: String, stream: Bool) throws
        -> (ToolChoicePromptPolicy.Prepared, BatchedToolStreamHandler) {
        let body = Data("""
            {"model":"gemma-4-26b-qat-4bit","messages":[{"role":"user","content":"Count it."}],"stream":true,
             "tools":[{"type":"function","function":{"name":"count_items","strict":true,"parameters":{
               "type":"object","properties":{"count":\(schema)},"required":["count"],"additionalProperties":false}}}]}
            """.utf8)
        let inbound = try ProviderLoop.decodeInboundChatRequest(body)
        var request = inbound.request
        request.streamToolCallDeltas = stream
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        // Mirror the scheduler: validate against caller declarations, not the
        // normalized render types passed to the Gemma parser/template.
        prepared.declaredTools = try #require(inbound.extensions.templateControls.declaredTools)
        let handler = try #require(try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "gemma4", streamToolCalls: stream))
        return (prepared, handler)
    }
}
