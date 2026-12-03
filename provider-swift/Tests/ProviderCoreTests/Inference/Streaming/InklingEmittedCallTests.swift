// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Inkling emitted calls after visible reasoning")
struct InklingEmittedCallTests {
    typealias Fixture = Inkling2ToolStreamRouterTests

    private struct Engine: MLXServerEngine {
        let frame: String
        let deltas: Bool
        var forcedRetry = false

        func availableModels() async throws -> [MLXServerModel] { [] }
        func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse { .init(tokens: []) }
        func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse { .init(text: "") }
        func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse { .init(tokens: []) }

        func streamChatCompletion(request: OpenAIChatCompletionRequest) async throws
            -> AsyncThrowingStream<MLXServerGenerationEvent, Error>
        {
            // The original schema requires an integer where the rendered schema accepts a string.
            let original = Fixture.tools.replacingOccurrences(of: #""location":{"type":"string"}"#,
                with: ##""location":{"$ref":"#/$defs/count"}"##)
                .replacingOccurrences(of: #""required":["location"]"#,
                    with: #""$defs":{"count":{"type":"integer"}},"required":["location"]"#)
            let declared = try JSONDecoder().decode([OpenAITool].self, from: Data(original.utf8))
            var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: Fixture.type)
                .withDeclaredTools(declared, modelType: Fixture.type)
            prepared.autoCallCheck = .everyCall
            prepared.strictCallsAsGenerated = true
            if forcedRetry {
                prepared = try #require(InklingAutoCallRetry.forced(prepared))
            }
            let upstream = AsyncStream<GenerationEvent> { continuation in
                continuation.yield(.chunk(Fixture.thought))
                for ch in frame { continuation.yield(.chunk(String(ch))) }
                continuation.yield(.info(promptTokens: 20, completionTokens: 16, tokensPerSecond: 0,
                    finishReason: "stop"))
                continuation.finish()
            }
            return try MultiModelBatchSchedulerEngine(registryProvider: { [:] })._testMakeEventStream(
                upstream: upstream, cancelUpstream: {}, prepared: prepared,
                releaseBox: OneShotRelease(release: { _ in }, modelId: request.model),
                nativeInklingChannels: true, inklingStreamsCalls: ToolStreamPreparation.streamsInklingCalls(
                    request: request, prepared: prepared, streamToolCalls: true, streamNativeToolCalls: deltas))
        }
    }

    @Test(arguments: [true, false])
    func committedResponseFinishesOnceWithTheOriginalCallOrAnError(deltas: Bool) async throws {
        let (request, _) = try Fixture.prepared()
        let valid = Fixture.call.replacingOccurrences(of: #""Paris""#, with: "7")
        let unknown = valid.replacingOccurrences(of: "get_weather", with: "missing")
        let answer = "<|message_model|><|content_text|>Paris.<|end_message|>"
        for (frame, finish) in [(valid, "tool_calls"), (unknown, "error"), (Fixture.call, "error"), (answer, "stop")] {
            var frames: [String] = []
            for try await event in try await MLXOpenAIService(engine: Engine(frame: frame, deltas: deltas))
                .streamChatCompletionFrames(request: request, frameGenerationErrors: true) {
                frames.append(event)
            }
            let chunks = frames.compactMap(ProviderLoop.parseStreamChunk)
            #expect(frames.contains { $0.contains("Need the weather.") })
            #expect(chunks.compactMap(\.finishReason) == [finish])
            let calls = chunks.flatMap { $0.toolCallsDelta ?? [] }
            #expect(calls.compactMap { $0.function?.name } == (frame == valid ? ["get_weather"] : []))
            #expect(chunks.compactMap(\.contentDelta).joined() == (frame == answer ? "Paris." : ""))
            if frame == valid {
                let args = calls.compactMap { $0.function?.arguments }.joined()
                #expect(try JSONDecoder().decode([String: Int].self, from: Data(args.utf8)) == ["location": 7])
            } else if finish == "error" {
                #expect(calls.isEmpty)
                #expect(frames.contains { $0.contains("\"error\":{") })
            }
        }
    }
    @Test func forcedRetryChecksTheOriginalSchema() async throws {
        let (request, _) = try Fixture.prepared()
        let stream = try await Engine(frame: Fixture.call, deltas: true, forcedRetry: true)
            .streamChatCompletion(request: request)
        do {
            for try await event in stream {
                if case .toolCallDelta = event { Issue.record("invalid retry call left") }
            }
            Issue.record("invalid retry succeeded")
        } catch let MultiModelBatchSchedulerEngineError.toolChoiceViolation(message) {
            #expect(message == ToolNoncomplianceCheck.schemaViolation)
        }
    }

    @Test func validFirstCallRemainsVisibleWhenALaterFrameFails() async throws {
        let (request, _) = try Fixture.prepared()
        let valid = Fixture.call.replacingOccurrences(of: #""Paris""#, with: "7")
        let service = MLXOpenAIService(engine: Engine(frame: valid + Fixture.call, deltas: true))
        var chunks: [ProviderLoop.StreamChunkExtract] = []
        for try await frame in try await service.streamChatCompletionFrames(request: request, frameGenerationErrors: true) {
            if let chunk = ProviderLoop.parseStreamChunk(frame) { chunks.append(chunk) }
        }
        #expect(chunks.flatMap { $0.toolCallsDelta ?? [] }.compactMap { $0.function?.name } == ["get_weather"])
        #expect(chunks.compactMap(\.finishReason) == ["error"])
    }

}
