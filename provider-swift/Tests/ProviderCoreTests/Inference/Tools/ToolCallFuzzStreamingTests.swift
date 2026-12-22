// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Adversarial streaming: unicode/partial argument frames, malformed frames,
/// parallel-call caps, and token-limit truncation for Gemma 4 and Qwen 4.
@Suite("T5 fuzz: Gemma 4 and Qwen 4 streaming tool calls")
struct ToolCallFuzzStreamingTests {
    private typealias Value = MLXLMCommon.JSONValue

    private static let tools: [OpenAITool] = [
        FuzzSupport.tool(name: "record", parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "note": .object(["type": .string("string")]),
                "count": .object(["type": .string("integer")]),
                "ratio": .object(["type": .string("number")]),
                "tags": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                ]),
            ]),
            "required": .array([.string("note"), .string("count")]),
            "additionalProperties": .bool(false),
        ])),
    ]

    private static let schema: Value = tools[0].function.parameters!

    private static let unicodeValue = FuzzValue.object([
        ("tags", .array([.string("a"), .string("é"), .string("日本語")])),
        ("ratio", .number("2.5")),
        ("note", .string("café 日本語 😀 two words")),
        ("count", .int(42)),
    ])

    private static func expectedArguments(_ value: FuzzValue) -> [String: Value] {
        guard case .object(let pairs) = value else { return [:] }
        return Dictionary(uniqueKeysWithValues: pairs.map { ($0, $1.jsonValue) })
    }

    private static func isSchemaValid(_ call: ToolCall) -> Bool {
        ToolConstraintValidation.satisfies(.object(call.function.arguments), jsonSchema: schema)
    }

    // MARK: Gemma 4

    // With the guard enabled the scheduler settles whole calls, not deltas.
    // Check both paths against the same independent expected arguments.
    private func guardedCalls(_ text: String, request: OpenAIChatCompletionRequest,
                              prepared: ToolChoicePromptPolicy.Prepared, chunking: Int) throws -> [ToolCall] {
        var router = try FuzzSupport.gemmaStreamingRouter(request: request, prepared: prepared)
        #expect(!router.streamsToolCalls)
        let events = try FuzzSupport.runStream(text, router: &router, chunking: chunking, finishToolCalls: false)
        #expect(events.isEmpty)
        let finished = try router.finishCompleteCalls(truncated: false)
        try router.checkNativeToolFailure()
        #expect(finished.residual?.isEmpty != false)
        let calls = ParallelToolCallPolicy.admitted(finished.calls, prepared: prepared)
        return try ToolCallSchemaGuard.settle(calls, prepared: prepared, modelID: prepared.guardModelID,
            modelType: prepared.guardModelType, responseStarted: router.responseStarted)
    }

    @Test func gemmaUnicodeCallSurvivesEveryChunkBoundary() throws {
        let frame = FuzzSupport.gemmaFrame(name: "record", value: Self.unicodeValue)
        let expected = Self.expectedArguments(Self.unicodeValue)
        let request = FuzzSupport.streamingRequest(tools: Self.tools, parallel: false, strict: true, model: "gemma-4-fuzz")
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        for chunking in [1, 2, 3, 5, 8, frame.count] {
            let calls = try guardedCalls(frame, request: request, prepared: prepared, chunking: chunking)
            #expect(calls.map(\.function.name) == ["record"])
            #expect(calls.map(\.function.arguments) == [expected])
        }
        try ToolCallSchemaGuard.$enabled.withValue(false) {
            try checkUnicodeFragments(frame, request: request, expected: expected)
        }
    }

    private func checkUnicodeFragments(_ frame: String, request: OpenAIChatCompletionRequest, expected: [String: Value]) throws {
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        for chunking in [1, 2, 3, 5, 8, frame.count] {
            var router = try FuzzSupport.gemmaStreamingRouter(request: request, prepared: prepared)
            let events = try FuzzSupport.runStream(frame, router: &router, chunking: chunking)
            let deltas = FuzzSupport.deltas(events)
            let content = events.compactMap { event -> String? in
                if case .content(let text) = event { return text }
                return nil
            }.joined()
            #expect(content.isEmpty, "chunking \(chunking) leaked content: \(content)")
            #expect(router.completedToolCalls.count == 1, "chunking \(chunking)")
            let call = try #require(router.completedToolCalls.first)
            #expect(call.function.name == "record")
            #expect(call.function.arguments == expected, "chunking \(chunking)")
            #expect(deltas.compactMap { $0.completed }.count == 1, "chunking \(chunking)")
            #expect(deltas.allSatisfy { $0.index == 0 }, "chunking \(chunking)")
            let joined = deltas.map { $0.arguments }.joined()
            #expect(try JSONDecoder().decode([String: Value].self, from: Data(joined.utf8)) == expected,
                    "chunking \(chunking)")
        }
    }

    @Test func gemmaParallelCallsRespectTheCap() throws {
        let first = FuzzValue.object([("note", .string("one")), ("count", .int(1))])
        let second = FuzzValue.object([("note", .string("two")), ("count", .int(2))])
        let text = FuzzSupport.gemmaFrame(name: "record", value: first)
            + FuzzSupport.gemmaFrame(name: "record", value: second)
        for parallel in [true, false] {
            let request = FuzzSupport.streamingRequest(
                tools: Self.tools, parallel: parallel, strict: true, model: "gemma-4-fuzz")
            let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
            for chunking in [1, 7, text.count] {
                let calls = try guardedCalls(text, request: request, prepared: prepared, chunking: chunking)
                let expected = (parallel ? [first, second] : [first]).map(Self.expectedArguments)
                #expect(calls.map(\.function.arguments) == expected)
                #expect(calls.map(\.function.name) == Array(repeating: "record", count: expected.count))
                #expect(calls.allSatisfy(Self.isSchemaValid))
            }
            try ToolCallSchemaGuard.$enabled.withValue(false) {
                let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
                for chunking in [1, 7, text.count] {
                    var router = try FuzzSupport.gemmaStreamingRouter(request: request, prepared: prepared)
                    let events = try FuzzSupport.runStream(text, router: &router, chunking: chunking)
                    let label = Comment(rawValue: "parallel \(parallel) chunking \(chunking)")
                    let expected = (parallel ? [first, second] : [first]).map(Self.expectedArguments)
                    #expect(router.completedToolCalls.map(\.function.arguments) == expected, label)
                    let completedIndexes = Set(FuzzSupport.deltas(events).filter { $0.completed != nil }.compactMap(\.index))
                    #expect(completedIndexes == Set(expected.indices), label)
                    #expect(router.completedToolCalls.allSatisfy(Self.isSchemaValid), label)
                }
            }
        }
    }

    @Test func gemmaTruncatedPrefixesNeverCompleteInvalidCalls() throws {
        let full = FuzzSupport.gemmaFrame(name: "record", value: Self.unicodeValue)
        let characters = Array(full)
        let candidates: [Int] = [
            0, 5, 12, 24, 36, 48, 60, 72, 84, 96, characters.count - 3, characters.count - 1,
        ]
        let offsets: [Int] = Set(candidates.filter { $0 > 0 && $0 < characters.count }).sorted()
        let request = FuzzSupport.streamingRequest(tools: Self.tools, parallel: false, strict: true, model: "gemma-4-fuzz")
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        for offset in offsets {
            let prefix = String(characters[0..<offset])
            var router = try FuzzSupport.gemmaStreamingRouter(request: request, prepared: prepared)
            var events: [MLXServerGenerationEvent] = []
            do {
                events = try FuzzSupport.runStream(
                    prefix, router: &router, chunking: 3,
                    truncated: true, cutAtLimit: true)
            } catch {
                // A strict call cut at the limit must never complete invalid.
            }
            #expect(router.completedToolCalls.allSatisfy(Self.isSchemaValid),
                    "offset \(offset) completed a schema-invalid call")
            let completedDeltas = FuzzSupport.deltas(events).compactMap(\.completed)
            #expect(completedDeltas.allSatisfy(Self.isSchemaValid),
                    "offset \(offset) exposed a schema-invalid completed delta")
            if offset > 14, offset < characters.count - 1 {
                #expect(router.truncatedToolCall || router.callsLeftOpenAtCut > 0
                    || router.completedToolCalls.isEmpty,
                    "offset \(offset) left neither a cut marker nor a call")
            }
        }
    }

    @Test func gemmaMalformedFramesNeverComplete() throws {
        let malformed = [
            "<|tool_call>call:record{note:<|\"|>oops<|\"|>,count:1<tool_call|>",
            "<|tool_call>call:record{note:<|\"|>oops<|\"|>,count:1}",
            "<|tool_call>call:record{1note:<|\"|>oops<|\"|>}<tool_call|>",
            "<|tool_call>call:record{note:<|\"|>oops<|\"|>,count:}<tool_call|>",
            "<|tool_call>call:record{note:<|\"|>oops<|\"|>,count:1,count:2}<tool_call|>",
        ]
        let request = FuzzSupport.streamingRequest(tools: Self.tools, parallel: false, strict: true, model: "gemma-4-fuzz")
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        for text in malformed {
            for chunking in [1, 4, text.count] {
                var router = try FuzzSupport.gemmaStreamingRouter(request: request, prepared: prepared)
                var events: [MLXServerGenerationEvent] = []
                do {
                    events = try FuzzSupport.runStream(text, router: &router, chunking: chunking)
                } catch {
                    // A closed call that fails validation is a typed refusal.
                }
                #expect(router.completedToolCalls.allSatisfy(Self.isSchemaValid), "\(text)")
                #expect(FuzzSupport.deltas(events).compactMap(\.completed).allSatisfy(Self.isSchemaValid), "\(text)")
            }
        }
    }

    // MARK: Qwen 4

    private static let qwenSchemaJSON = #"""
        {"type":"object","properties":{
          "note":{"type":"string"},
          "count":{"type":"integer"},
          "ratio":{"type":"number"},
          "tags":{"type":"array","items":{"type":"string"}}},
          "required":["note","count"],"additionalProperties":false}
        """#

    private static func qwenJSON(strict: Bool) -> String {
        #"[{"type":"function","function":{"name":"record","description":"fuzz","strict":\#(strict),"parameters":\#(qwenSchemaJSON)}}]"#
    }

    private static func qwenStreaming(
        body: String
    ) throws -> (request: OpenAIChatCompletionRequest, prepared: ToolChoicePromptPolicy.Prepared,
                handler: BatchedToolStreamHandler) {
        var (request, prepared) = try StrictToolFixture.prepared(body, modelType: "qwen4_moe")
        request.streamToolCallDeltas = true
        let declared = prepared.declaredTools
        prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "qwen4_moe")
        prepared.declaredTools = declared
        let handler = try #require(try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "qwen4_moe", streamToolCalls: true))
        return (request, prepared, handler)
    }

    private static func completeQwenCalls(
        _ text: String,
        prepared: ToolChoicePromptPolicy.Prepared,
        handler: BatchedToolStreamHandler,
        chunking: Int
    ) throws -> (events: [MLXServerGenerationEvent], calls: [ToolCall]) {
        var router = NativeToolStreamRouter(
            handler: handler, requiresToolCall: false, nativePrefix: nil, streamedCalls: prepared)
        let events = try FuzzSupport.runStream(
            text, router: &router, chunking: chunking, finishToolCalls: false)
        let finished = try router.finishCompleteCalls(truncated: false)
        let calls = ParallelToolCallPolicy.admitted(finished.calls, prepared: prepared)
        try ToolConstraintValidation.validate(calls, prepared: prepared)
        return (events, calls)
    }

    @Test func qwen4UnicodeCallSurvivesEveryChunkBoundary() throws {
        let frame = FuzzSupport.qwenFrame(name: "record", value: Self.unicodeValue)
        let expected = Self.expectedArguments(Self.unicodeValue)
        let body = StrictToolFixture.body(tools: Self.qwenJSON(strict: false), parallel: true, maxTokens: 512)
        for chunking in [1, 2, 3, 5, 8, frame.count] {
            let (_, prepared, handler) = try Self.qwenStreaming(body: body)
            let (events, calls) = try Self.completeQwenCalls(
                frame, prepared: prepared, handler: handler, chunking: chunking)
            let content = events.compactMap { event -> String? in
                if case .content(let text) = event { return text }
                return nil
            }.joined()
            #expect(content.isEmpty, "chunking \(chunking) leaked content: \(content)")
            #expect(calls.count == 1, "chunking \(chunking)")
            let call = try #require(calls.first)
            #expect(call.function.name == "record")
            #expect(call.function.arguments == expected, "chunking \(chunking)")
            #expect(handler.parseFailureCount == 0, "chunking \(chunking)")
        }
    }

    @Test func qwen4ParallelCallsRespectTheCap() throws {
        let first = FuzzValue.object([("note", .string("one")), ("count", .int(1))])
        let second = FuzzValue.object([("note", .string("two")), ("count", .int(2))])
        let text = FuzzSupport.qwenFrame(name: "record", value: first)
            + FuzzSupport.qwenFrame(name: "record", value: second)
        for parallel in [true, false] {
            let body = StrictToolFixture.body(
                tools: Self.qwenJSON(strict: true), parallel: parallel, maxTokens: 512)
            for chunking in [1, 7, text.count] {
                let (_, prepared, handler) = try Self.qwenStreaming(body: body)
                let (_, calls) = try Self.completeQwenCalls(
                    text, prepared: prepared, handler: handler, chunking: chunking)
                let label = "parallel \(parallel) chunking \(chunking)"
                if parallel {
                    #expect(calls.count == 2, Comment(rawValue: label))
                    #expect(calls.map { $0.function.arguments }
                        == [Self.expectedArguments(first), Self.expectedArguments(second)], Comment(rawValue: label))
                } else {
                    #expect(calls.count == 1, Comment(rawValue: label))
                    #expect(calls.first?.function.arguments == Self.expectedArguments(first), Comment(rawValue: label))
                }
                #expect(calls.allSatisfy(Self.isSchemaValid), Comment(rawValue: label))
            }
        }
    }

    @Test func qwen4TruncatedPrefixesNeverCompleteInvalidCalls() throws {
        let full = FuzzSupport.qwenFrame(name: "record", value: Self.unicodeValue)
        let characters = Array(full)
        let candidates: [Int] = [
            0, 8, 16, 24, 32, 48, 64, 80, 96, characters.count - 4, characters.count - 1,
        ]
        let offsets: [Int] = Set(candidates.filter { $0 > 0 && $0 < characters.count }).sorted()
        let body = StrictToolFixture.body(tools: Self.qwenJSON(strict: true), parallel: false, maxTokens: 512)
        for offset in offsets {
            let prefix = String(characters[0..<offset])
            let (_, prepared, handler) = try Self.qwenStreaming(body: body)
            var router = NativeToolStreamRouter(
                handler: handler, requiresToolCall: false, nativePrefix: nil, streamedCalls: prepared)
            var events: [MLXServerGenerationEvent] = []
            do {
                events = try FuzzSupport.runStream(
                    prefix, router: &router, chunking: 3, truncated: true, cutAtLimit: true)
            } catch {
                // A strict cut call must be dropped/refused, never completed invalid.
            }
            #expect(router.completedToolCalls.allSatisfy(Self.isSchemaValid),
                    "offset \(offset) completed a schema-invalid call")
            let completedDeltas = FuzzSupport.deltas(events).compactMap(\.completed)
            #expect(completedDeltas.allSatisfy(Self.isSchemaValid),
                    "offset \(offset) exposed a schema-invalid completed delta")
        }
    }

    @Test func qwen4MalformedFramesNeverCompleteInvalidCalls() throws {
        let malformed = [
            "<tool_call>\n<function=record>\n<parameter=note>\noops\n</parameter>\n</function>\n</tool_call>",
            "<tool_call>\n<function=delete_all>\n<parameter=note>\noops\n</parameter>\n</function>\n</tool_call>",
            "<tool_call>\n<function=record>\n<parameter=note>\noops\n</parameter>\n<parameter=count>\n1\n",
            "<tool_call>\n<function=record>\n<parameter=note>\noops\n</parameter>\n<parameter=count>\nnot-an-int\n</parameter>\n</function>\n</tool_call>",
            "<tool_call>\n<function=record>\n<parameter=note>\noops\n</parameter>\n<parameter=count>\n1\n</parameter>\n<parameter=tags>\n[1,2\n</parameter>\n</function>\n</tool_call>",
        ]
        let body = StrictToolFixture.body(tools: Self.qwenJSON(strict: true), parallel: false, maxTokens: 512)
        for text in malformed {
            for chunking in [1, 5, text.count] {
                let (_, prepared, handler) = try Self.qwenStreaming(body: body)
                var router = NativeToolStreamRouter(
                    handler: handler, requiresToolCall: false, nativePrefix: nil, streamedCalls: prepared)
                var events: [MLXServerGenerationEvent] = []
                do {
                    events = try FuzzSupport.runStream(text, router: &router, chunking: chunking)
                } catch {
                    // Refused malformed/undeclared call.
                }
                #expect(router.completedToolCalls.allSatisfy(Self.isSchemaValid), "\(text.debugDescription)")
                #expect(FuzzSupport.deltas(events).compactMap(\.completed).allSatisfy(Self.isSchemaValid),
                        "\(text.debugDescription)")
            }
        }
    }
}
