// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// A Qwen XML call's arguments leave in the order the model wrote them, on
/// every path: streamed as fragments, published whole (a buffered `strict`
/// call, a forced call) and complete. Qwen4 keeps its withheld framing, so its
/// calls take the complete path only.
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Tool-call arguments in generation order", .toolCallSchemaGuardOff)
struct ToolArgumentOrderStreamTests {
    private typealias F = StrictToolFixture

    /// `F.validOrder` as written: customer, items, unit, count, code (sorted
    /// would be code, count, customer, items, unit). Nested objects stay
    /// key-sorted.
    static let generationOrder =
        #"{"customer":{"name":"Ada","zip":94110},"items":[{"qty":2,"sku":"A-1"},{"qty":1,"sku":"B-2"}],"#
        + #""unit":"celsius","count":3,"code":"007 \"quoted\" <b>bold</b>"}"#

    static let named = #"{"type":"function","function":{"name":"place_order"}}"#

    /// The streamed arguments a client concatenates, and the completed call;
    /// nil when the handler does not expose calls while they are generated.
    private static func streamed(_ body: String, modelType: String, buffersStrict: Bool = false,
                                 chunking: Int) throws -> (arguments: String, call: ToolCall, deltas: Int)? {
        var (request, prepared) = try F.prepared(body, modelType: modelType)
        request.streamToolCallDeltas = true
        let declared = prepared.declaredTools
        prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        prepared.declaredTools = declared
        prepared.configureClientStream(true, request: request, modelType: modelType,
            returnsStrictAsGenerated: !buffersStrict)
        let handler = try #require(try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: modelType, streamToolCalls: true))
        guard handler.streamsCalls else { return nil }
        var router = NativeToolStreamRouter(handler: handler, requiresToolCall: prepared.requiresToolCall,
            nativePrefix: nil, streamedCalls: prepared)
        var events: [MLXServerGenerationEvent] = []
        let characters = Array(F.validOrder)
        for start in stride(from: 0, to: characters.count, by: chunking) {
            events += try router.process(String(characters[start..<min(start + chunking, characters.count)]))
        }
        events += try router.finishText()
        events += try router.finishToolCalls(truncated: false)
        let deltas = events.compactMap { if case .toolCallDelta(let delta) = $0 { delta } else { nil } }
        let call = try #require(deltas.last?.completed)
        #expect(router.completedToolCalls == [call])
        return (deltas.map(\.arguments).joined(), call,
                deltas.filter { !$0.arguments.isEmpty }.count)
    }

    private static func wire(_ call: ToolCall) throws -> String {
        String(decoding: try call.function.encodedArguments(using: .openAIServer), as: UTF8.self)
    }

    @Test(arguments: ["qwen3_5", "qwen4_moe"])
    func streamedForcedAndCompleteCallsKeepGenerationOrder(modelType: String) throws {
        for choice in [nil, #""required""#, Self.named] {
            for chunking in [1, 7, 4096] {
                let run = try Self.streamed(F.body(tools: F.order, choice: choice), modelType: modelType,
                    chunking: chunking)
                guard modelType != "qwen4_moe" else {
                    #expect(run == nil, "Qwen4 withholds its calls")
                    continue
                }
                let streamed = try #require(run, "\(modelType) \(choice ?? "auto")")
                #expect(streamed.arguments == Self.generationOrder, "\(modelType) \(choice ?? "auto") \(chunking)")
                #expect(try Self.wire(streamed.call) == Self.generationOrder)
            }
            // The complete (non-stream) call: the Chat and Responses
            // serializers write `encodedArguments(using:)`.
            let (request, prepared) = try F.prepared(F.body(tools: F.order, choice: choice), modelType: modelType)
            let calls = try F.calls(F.validOrder, request, prepared, modelType: modelType)
            #expect(try calls.map(Self.wire) == [Self.generationOrder], "\(modelType) \(choice ?? "auto")")
            #expect(calls.first?.function.argumentPairs?.map(\.name)
                == ["customer", "items", "unit", "count", "code"])
        }
    }

    /// A `strict` Qwen 3.6 call published whole (`buffersStrictQwen36Calls`):
    /// one fragment, in generation order.
    @Test func aBufferedStrictCallPublishesGenerationOrder() throws {
        let body = F.body(tools: F.order, model: "qwen3.6-35b-a3b-vl-mtp-mxfp8")
        for chunking in [1, 7, 4096] {
            let run = try #require(
                try Self.streamed(body, modelType: "qwen3_5_moe", buffersStrict: true, chunking: chunking))
            #expect(run.deltas == 1)
            #expect(run.arguments == Self.generationOrder, "\(chunking)")
        }
    }
}
