// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// Generated JSON is read at most 64 levels deep, as a request body is
/// (`JSONNestingLimit`). Past that, a call or a JSON answer fails or stays
/// text for its own request. Each case runs on a detached task, the stack a
/// request's forwarding task has: without the bound, these depths exhaust it.
@Suite("Generated JSON nesting")
struct GeneratedJSONNestingTests {
    /// Levels from the document's root: 65 is the first refused.
    static let pastTheBound = [65, 500, 100_000]

    static func objects(_ depth: Int) -> String {
        String(repeating: #"{"a":"#, count: depth) + "1" + String(repeating: "}", count: depth)
    }

    /// One tool, declared without `strict`, whose parameter admits any value.
    static let anyTool = #"[{"type":"function","function":{"name":"save","parameters":{"type":"object","#
        + #""properties":{"data":{}}}}}]"#

    enum Outcome: Equatable, Sendable {
        case calls(Int)
        case failed
    }

    /// A streaming client can receive whole calls. Follow the scheduler's
    /// selected route and validate the calls that actually leave it.
    static func routeQwen(_ text: String, streamToolCalls: Bool, guarded: Bool) async -> Outcome {
        await Task.detached { () -> Outcome in
            ToolCallSchemaGuard.$enabled.withValue(guarded) {
                do {
                    let body = StrictToolFixture.body(tools: anyTool)
                    let inbound = try ProviderLoop.decodeInboundChatRequest(Data(body.utf8))
                    var request = inbound.request
                    request.streamToolCallDeltas = streamToolCalls
                    let type = "qwen3_5"
                    var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: type)
                        .withDeclaredTools(inbound.extensions.templateControls.declaredTools, modelType: type)
                    prepared.guardModelID = request.model
                    prepared.guardModelType = type
                    let handler = try #require(try ToolStreamPreparation.makeHandler(
                        request: request, prepared: prepared, modelType: type, streamToolCalls: streamToolCalls))
                    var router = NativeToolStreamRouter(handler: handler, requiresToolCall: false,
                        nativePrefix: nil, streamedCalls: streamToolCalls ? prepared : nil)
                    #expect(router.streamsToolCalls == (streamToolCalls && !guarded))
                    let chars = Array(text)
                    for i in stride(from: 0, to: chars.count, by: 256) {
                        _ = try router.process(String(chars[i..<min(i + 256, chars.count)]))
                    }
                    _ = try router.finishText()
                    if router.streamsToolCalls {
                        _ = try router.finishToolCalls(truncated: false)
                        try router.checkNativeToolFailure()
                        try ToolConstraintValidation.validate(router.completedToolCalls, prepared: prepared,
                            responseStarted: router.responseStarted)
                        return .calls(router.completedToolCalls.count)
                    }
                    let finished = try router.finishCompleteCalls(truncated: false)
                    try router.checkNativeToolFailure()
                    let admitted = ParallelToolCallPolicy.admitted(finished.calls, prepared: prepared)
                    var calls = try ToolCallSchemaGuard.settle(admitted, prepared: prepared,
                        modelID: request.model, modelType: type, responseStarted: router.responseStarted)
                    _ = try ToolConstraintValidation.validateWithheld(&calls, prepared: prepared,
                        cutAtLimit: false, responseStarted: router.responseStarted)
                    return .calls(calls.count)
                } catch {
                    return .failed
                }
            }
        }.value
    }

    static func qwenCall(arguments: String) -> String {
        "<tool_call>\n{\"name\":\"save\",\"arguments\":{\"data\":\(arguments)}}\n</tool_call>"
    }

    @Test("A Qwen 3.5 JSON call at the bound is a call", arguments: [true, false])
    func qwenCallAtTheBound(guarded: Bool) async {
        // The call, its arguments and 62 levels: 64.
        for streamToolCalls in [false, true] {
            let outcome = await Self.routeQwen(Self.qwenCall(arguments: Self.objects(62)),
                                               streamToolCalls: streamToolCalls, guarded: guarded)
            #expect(outcome == .calls(1), "\(streamToolCalls): \(outcome)")
        }
    }

    @Test("A Qwen 3.5 JSON call past the bound is no call", arguments: pastTheBound, [true, false])
    func qwenCallPastTheBound(depth: Int, guarded: Bool) async {
        for streamToolCalls in [false, true] {
            let outcome = await Self.routeQwen(Self.qwenCall(arguments: Self.objects(depth - 2)),
                                               streamToolCalls: streamToolCalls, guarded: guarded)
            #expect(outcome == .calls(0) || outcome == .failed, "\(depth) \(streamToolCalls): \(outcome)")
        }
    }

    @Test(arguments: [2, 32, 60])
    func guardedQwenCallBelowTheBound(depth: Int) async {
        let outcome = await Self.routeQwen(Self.qwenCall(arguments: Self.objects(depth)),
                                           streamToolCalls: true, guarded: true)
        #expect(outcome == .calls(1))
    }

    /// Whether GPT-OSS's answer recovery reads a final answer whose `data`
    /// is `arguments` as a call.
    static func recoversGPTOSSAnswer(_ arguments: String) async -> Bool? {
        await Task.detached {
            guard let request = try? ProviderLoop.decodeOpenAIRequest(Data(StrictToolFixture.body(tools: anyTool).utf8)),
                  let prepared = try? ToolChoicePromptPolicy.prepare(request, modelType: "gpt_oss") else { return nil }
            let answer = "<|start|>assistant<|channel|>final<|message|>{\"data\":\(arguments)}"
            return GPTOSSToolCallRecovery.answerCall(afterExit: answer, prepared: prepared) != nil
        }.value
    }

    @Test("A GPT-OSS answer past the bound is not read as a call", arguments: pastTheBound)
    func gptOSSAnswerPastTheBound(depth: Int) async {
        // Its arguments object and 63 levels: 64.
        #expect(await Self.recoversGPTOSSAnswer(Self.objects(63)) == true)
        #expect(await Self.recoversGPTOSSAnswer(Self.objects(depth - 1)) == false)
    }

    /// Whether a JSON answer's check accepts `content`; nil when the format
    /// cannot be built.
    static func acceptsJSONAnswer(_ content: String) async -> Bool? {
        await Task.detached {
            let profile = JSONAnswerProfile.glm5Next
            guard let format = try? JSONAnswerFormat(.jsonObject(), forbidding: profile.contentMarkers,
                                                     family: profile.family) else { return nil }
            return (try? format.validate(content: content, finishReason: "stop")) != nil
        }.value
    }

    /// Whether GLM 5's JSON answer check accepts `content`.
    static func acceptsGLM5Answer(_ content: String) async -> Bool {
        await Task.detached {
            let format = GLM5NextResponseFormat(format: .jsonObject(), schema: nil, schemaMiss: .refuse)
            return (try? format.validatedContent(content, finishReason: "stop")) != nil
        }.value
    }

    @Test("A JSON answer past the bound fails its request", arguments: pastTheBound)
    func jsonAnswerPastTheBound(depth: Int) async {
        #expect(await Self.acceptsJSONAnswer(Self.objects(64)) == true)
        #expect(await Self.acceptsJSONAnswer(Self.objects(depth)) == false)
        #expect(await Self.acceptsGLM5Answer(Self.objects(64)))
        #expect(await !Self.acceptsGLM5Answer(Self.objects(depth)))
    }
}
