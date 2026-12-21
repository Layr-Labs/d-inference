// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// Gemma 4 `auto` calls are checked like `strict` ones until the response
/// starts, and leave whole so that a call can still be refused
/// (`GemmaAutoCallCheck`).
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Gemma auto calls: checked before the response starts", .toolCallSchemaGuardOff)
struct GemmaAutoCallCheckTests {
    static let tools = #","tools":[{"type":"function","function":{"name":"get_weather","parameters":{"type":"object","properties":{"location":{"type":"string"},"days":{"type":"integer"}},"required":["location"],"additionalProperties":false}}}]"#

    static func request(choice: String = "auto") throws -> OpenAIChatCompletionRequest {
        let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"tool_choice":""# + choice
            + #"","messages":[{"role":"user","content":"Weather in Paris?"}]"# + tools + "}"
        var request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        request.streamToolCallDeltas = true
        return request
    }

    static func prepared(_ request: OpenAIChatCompletionRequest, checked: Bool) throws
        -> ToolChoicePromptPolicy.Prepared
    {
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        prepared.clientStreams = true
        prepared.validatesAutoCallsBeforeStart = checked
        return prepared
    }

    static func call(_ arguments: [String: MLXLMCommon.JSONValue]) -> ToolCall {
        ToolCall(function: .init(name: "get_weather", arguments: arguments))
    }

    /// The forwarder over a scripted Gemma 4 output: the calls the client
    /// receives, whether any content left, and the error that ended it.
    static func serve(_ text: [String], checked: Bool, finish: String? = nil, settleAtLimit: Bool = false) async throws
        -> (calls: [ToolCall], content: String, error: (any Error)?)
    {
        let request = try Self.request()
        var prepared = try Self.prepared(request, checked: checked)
        prepared.settlesGemmaFrameAtLimit = settleAtLimit
        let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "gemma4", streamToolCalls: true,
            gemmaAutoToolGrammar: false)
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for chunk in text { upstream.continuation.yield(.chunk(chunk)) }
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: 12, tokensPerSecond: 0,
            finishReason: finish))
        upstream.continuation.finish()
        let stream = try MultiModelBatchSchedulerEngine(registryProvider: { [:] })._testMakeEventStream(
            upstream: upstream.stream, cancelUpstream: {}, prepared: prepared,
            releaseBox: OneShotRelease(release: { _ in }, modelId: request.model), toolHandler: handler)
        var calls: [ToolCall] = []
        var content = ""
        do {
            for try await event in stream {
                switch event {
                case .content(let text): content += text
                case .toolCall(let call): calls.append(call)
                case .toolCallDelta(let delta): if let call = delta.completed { calls.append(call) }
                default: break
                }
            }
        } catch {
            return (calls, content, error)
        }
        return (calls, content, nil)
    }

    @Test(arguments: [false, true])
    func wholeCallAtLimitUsesTheSameValidationAsNaturalStop(trailingFrame: Bool) async throws {
        let whole = "<|tool_call>call:get_weather{days:3}"
        let suffix = trailingFrame ? "<|tool_call>call:get_weather{days:" : ""
        for checked in [false, true] {
            let natural = try await Self.serve([whole + "<tool_call|>"], checked: checked)
            let cut = try await Self.serve([whole + suffix], checked: checked, finish: "length", settleAtLimit: true)
            #expect(cut.content.isEmpty)
            #expect(cut.calls == natural.calls)
            #expect((cut.error == nil) == (natural.error == nil))
            #expect((cut.error != nil) == checked)
        }
    }

    @Test func theSwitchIsOnUnlessSetOffAndOnlyForGemma4() {
        #expect(GemmaAutoCallCheck.environmentKey == "DARKBLOOM_GEMMA_AUTO_CALL_CHECK")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(GemmaAutoCallCheck.environmentKey))
        for modelType in ["gemma4", "gemma4_text"] {
            #expect(GemmaAutoCallCheck.applies(modelType: modelType, enabled: true), "\(modelType)")
            #expect(!GemmaAutoCallCheck.applies(modelType: modelType, enabled: false), "\(modelType)")
        }
        for other in ["qwen3_5", "gpt_oss", "diffusion_gemma", Inkling2ModelIdentity.modelType] {
            #expect(!GemmaAutoCallCheck.applies(modelType: other, enabled: true), "\(other)")
        }
        #expect(!GemmaAutoCallCheck.applies(modelType: nil, enabled: true))
    }

    @Test func checkedAutoCallsLeaveWholeWithoutAutoGrammarAndStreamWhenCovered() throws {
        func streams(_ request: OpenAIChatCompletionRequest, checked: Bool, autoGrammar: Bool) throws -> Bool {
            try ToolStreamPreparation.makeHandler(request: request,
                prepared: Self.prepared(request, checked: checked), modelType: "gemma4",
                streamToolCalls: true, gemmaAutoToolGrammar: autoGrammar)?.streamsCalls == true
        }
        #expect(try streams(Self.request(), checked: false, autoGrammar: false))
        #expect(try !streams(Self.request(), checked: true, autoGrammar: false))
        #expect(try streams(Self.request(), checked: true, autoGrammar: true))
        #expect(try streams(Self.request(choice: "required"), checked: true, autoGrammar: false))
    }

    @Test func aBreakingCallIsRefusedBeforeTheResponseStartsAndReturnedAfter() throws {
        let request = try Self.request()
        let checked = try Self.prepared(request, checked: true)
        let unchecked = try Self.prepared(request, checked: false)
        try ToolConstraintValidation.validate(
            [Self.call(["location": .string("Paris"), "days": .int(3)])], prepared: checked, responseStarted: false)
        let breaking = [
            Self.call(["days": .int(3)]),
            Self.call(["location": .string("Paris"), "unit": .string("C")]),
            Self.call(["location": .string("Paris"), "days": .string("3")]),
        ]
        for bad in breaking {
            try ToolConstraintValidation.validate([bad], prepared: unchecked, responseStarted: false)
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([bad], prepared: checked, responseStarted: false)
            }
            try ToolConstraintValidation.validate([bad], prepared: checked, responseStarted: true)
        }
    }

    @Test func theForwarderRefusesABreakingCallOnlyBeforeAnythingLeft() async throws {
        let missing = "<|tool_call>call:get_weather{days:3}<tool_call|>"
        let valid = #"<|tool_call>call:get_weather{location:<|"|>Paris<|"|>,days:3}<tool_call|>"#

        let refused = try await Self.serve([missing], checked: true)
        #expect(refused.calls.isEmpty && refused.content.isEmpty)
        guard case .toolChoiceViolation? = refused.error as? MultiModelBatchSchedulerEngineError else {
            Issue.record("expected a tool_choice violation, got \(String(describing: refused.error))"); return
        }

        let served = try await Self.serve([valid], checked: true)
        #expect(served.error == nil)
        #expect(served.calls == [Self.call(["location": .string("Paris"), "days": .int(3)])])

        // Once content left, the call leaves as generated, as without the check.
        let started = try await Self.serve(["Checking.\n", missing], checked: true)
        #expect(started.error == nil && started.content == "Checking.\n")
        #expect(started.calls == [Self.call(["days": .int(3)])])
        let unchecked = try await Self.serve([missing], checked: false)
        #expect(unchecked.error == nil && unchecked.calls == [Self.call(["days": .int(3)])])
    }
}
