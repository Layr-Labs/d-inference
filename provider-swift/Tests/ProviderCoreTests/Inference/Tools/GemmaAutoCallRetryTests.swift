import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The same-Mac retry of a Gemma 4 `auto` request whose call is refused before
/// anything left (`GemmaAutoCallRetry`): served once more as a `required` call
/// that Gemma's tool grammar holds to its schema, through Inkling 2's retry
/// machinery (`InklingAutoCallRetry`).
@Suite("Gemma 4 auto call retry on the same Mac")
struct GemmaAutoCallRetryTests {
    typealias Events = AsyncThrowingStream<MLXServerGenerationEvent, Error>
    static let refusal = MultiModelBatchSchedulerEngineError.toolChoiceViolation("tool call arguments violate the schema")

    static func events(_ events: [MLXServerGenerationEvent], failing error: Error? = nil) -> Events {
        Events { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish(throwing: error)
        }
    }

    static func autoPrepared() throws -> (OpenAIChatCompletionRequest, ToolChoicePromptPolicy.Prepared) {
        let request = try GemmaAutoCallCheckTests.request()
        return (request, try GemmaAutoCallCheckTests.prepared(request, checked: true))
    }

    @Test func theSwitchIsOnUnlessSetOffAndReachesTheLaunchdJob() {
        let key = GemmaAutoCallRetry.environmentKey
        #expect(key == "DARKBLOOM_GEMMA_AUTO_CALL_RETRY")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        for (raw, on) in [(nil, true), ("", true), ("0", false), ("off", false), (" False ", false), ("NO", false),
                          ("1", true), (" On ", true)] as [(String?, Bool)] {
            #expect(InklingToolHeartbeatHold.isEnabled(raw) == on, "\(raw ?? "unset")")
        }
        if ProcessInfo.processInfo.environment[key] == nil { #expect(GemmaAutoCallRetry.enabled) }
    }

    @Test func onlyGemma4WithItsAutoCallCheckOn() {
        for modelType in ["gemma4", "gemma4_text"] {
            #expect(GemmaAutoCallRetry.applies(modelType: modelType, enabled: true, checked: true), "\(modelType)")
            #expect(!GemmaAutoCallRetry.applies(modelType: modelType, enabled: false, checked: true), "\(modelType)")
            #expect(!GemmaAutoCallRetry.applies(modelType: modelType, enabled: true, checked: false), "\(modelType)")
        }
        for other in ["diffusion_gemma", "qwen3_5", Inkling2ModelIdentity.modelType] {
            #expect(!GemmaAutoCallRetry.applies(modelType: other, enabled: true, checked: true), "\(other)")
        }
        #expect(!GemmaAutoCallRetry.applies(modelType: nil, enabled: true, checked: true))
    }

    @Test func aCheckedAutoRequestWithToolsIsAdmittedAndServedAsRequired() throws {
        let (request, prepared) = try Self.autoPrepared()
        #expect(GemmaAutoCallRetry.admits(prepared: prepared, request: request, modelType: "gemma4",
            logprobs: false, enabled: true, checked: true))
        #expect(!GemmaAutoCallRetry.admits(prepared: prepared, request: request, modelType: "gemma4",
            logprobs: true, enabled: true, checked: true))
        #expect(!GemmaAutoCallRetry.admits(prepared: prepared, request: request, modelType: "gemma4",
            logprobs: false, enabled: false, checked: true))
        // The retry is the same prompt as `required` over the declared tools,
        // compiled for the grammar.
        let forced = try #require(InklingAutoCallRetry.forced(prepared))
        #expect(forced.mode == .required)
        #expect(forced.compiledTools?.isEmpty == false)
        #expect(forced.messages.count == prepared.messages.count)
        // A forced choice is never retried this way.
        let required = try GemmaAutoCallCheckTests.request(choice: "required")
        let forcedPrepared = try GemmaAutoCallCheckTests.prepared(required, checked: true)
        #expect(!GemmaAutoCallRetry.admits(prepared: forcedPrepared, request: required, modelType: "gemma4",
            logprobs: false, enabled: true, checked: true))
    }

    /// A refusal with nothing sent is served once more; the response is the retry's.
    @Test func aRefusedCallIsServedByTheRetry() async {
        let call = MLXServerGenerationEvent.content("framed call")
        let spliced = InklingAutoCallRetry.splice(first: Self.events([], failing: Self.refusal),
            retryable: InklingAutoCallRetry.isRetryable) { Self.events([call]) }
        var received: [MLXServerGenerationEvent] = []
        var failure: Error?
        do {
            for try await event in spliced { received.append(event) }
        } catch {
            failure = error
        }
        #expect(failure == nil)
        #expect(received == [call])
    }
}
