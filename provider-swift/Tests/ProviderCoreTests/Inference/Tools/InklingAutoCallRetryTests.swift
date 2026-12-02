import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The same-Mac retry of an Inkling 2 `auto` request whose call is refused
/// before anything left (`InklingAutoCallRetry`): served once more as a framed
/// `required` call, the response and its usage the retry's alone.
@Suite("Inkling 2 auto call retry on the same Mac")
struct InklingAutoCallRetryTests {
    typealias F = InklingForcedToolCallTests
    typealias Events = AsyncThrowingStream<MLXServerGenerationEvent, Error>

    static let heartbeat = InklingWithheldReasoningHeartbeat.event
    static let refusal = MultiModelBatchSchedulerEngineError.toolChoiceViolation("native Inkling tool output is invalid")

    static func events(_ events: [MLXServerGenerationEvent], failing error: Error? = nil) -> Events {
        Events { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish(throwing: error)
        }
    }

    static func collect(_ stream: Events) async -> (events: [MLXServerGenerationEvent], error: Error?) {
        var events: [MLXServerGenerationEvent] = []
        do {
            for try await event in stream { events.append(event) }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }

    final class Retries: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func record() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    static func request(_ choice: Any = "auto", json: Bool = false) throws -> OpenAIChatCompletionRequest {
        var body: [String: Any] = [
            "model": "thinkingmachines/Inkling-2-Mini",
            "messages": [["role": "user", "content": "What is 2 + 2?"]],
            "tools": [F.weather, F.calculate],
            "tool_choice": choice,
        ]
        if json { body["response_format"] = ["type": "json_object"] }
        return try ProviderLoop.decodeOpenAIRequest(try JSONSerialization.data(withJSONObject: body),
            modelType: "inkling2_loop")
    }

    // MARK: - The splice

    @Test func aCallRefusedBeforeAnythingLeftIsServedOnceMore() async throws {
        let retries = Retries()
        let call = MLXServerGenerationEvent.content("framed call")
        let spliced = InklingAutoCallRetry.splice(first: Self.events([Self.heartbeat], failing: Self.refusal),
            retryable: InklingAutoCallRetry.isRetryable) {
            retries.record()
            return Self.events([Self.heartbeat, call])
        }
        let (events, error) = await Self.collect(spliced)
        #expect(error == nil)
        #expect(retries.value == 1)
        // Only the heartbeat, an empty delta, preceded the retry's own events.
        #expect(events == [Self.heartbeat, Self.heartbeat, call])
    }

    @Test func noRetryOnceAnythingButTheHeartbeatLeft() async throws {
        let retries = Retries()
        let reasoning = MLXServerGenerationEvent.parsed(.init(content: "", reasoningContent: "Thinking."))
        let spliced = InklingAutoCallRetry.splice(first: Self.events([reasoning], failing: Self.refusal),
            retryable: InklingAutoCallRetry.isRetryable) {
            retries.record()
            return Self.events([])
        }
        let (events, error) = await Self.collect(spliced)
        #expect(retries.value == 0)
        #expect(events == [reasoning])
        #expect(InklingAutoCallRetry.isRetryable(try #require(error)))
    }

    @Test func otherFailuresAreNotRetried() async throws {
        let retries = Retries()
        let spliced = InklingAutoCallRetry.splice(
            first: Self.events([Self.heartbeat], failing: MultiModelBatchSchedulerEngineError.generationFailed("boom")),
            retryable: InklingAutoCallRetry.isRetryable) {
            retries.record()
            return Self.events([])
        }
        let (_, error) = await Self.collect(spliced)
        #expect(retries.value == 0)
        #expect(!InklingAutoCallRetry.isRetryable(try #require(error)))
        #expect(!InklingAutoCallRetry.isRetryable(CancellationError()))
        #expect(InklingAutoCallRetry.isRetryable(Self.refusal))
    }

    @Test func aRetryThatCannotStartLeavesTheFirstRefusal() async throws {
        let spliced = InklingAutoCallRetry.splice(first: Self.events([], failing: Self.refusal),
            retryable: InklingAutoCallRetry.isRetryable) { throw InklingAutoCallRetry.NotRetried() }
        let (events, error) = await Self.collect(spliced)
        #expect(events.isEmpty)
        let refusal = try #require(error as? MultiModelBatchSchedulerEngineError)
        guard case .toolChoiceViolation(let message) = refusal else {
            Issue.record("unexpected \(refusal)")
            return
        }
        #expect(message == "native Inkling tool output is invalid")
    }

    @Test func theRetryIsServedOnceOnly() async {
        let retries = Retries()
        let spliced = InklingAutoCallRetry.splice(first: Self.events([], failing: Self.refusal),
            retryable: InklingAutoCallRetry.isRetryable) {
            retries.record()
            return Self.events([Self.heartbeat], failing: Self.refusal)
        }
        let (events, error) = await Self.collect(spliced)
        #expect(retries.value == 1)
        #expect(events == [Self.heartbeat])
        #expect(error != nil)
    }

    @Test func aResponseThatSucceedsIsUnchanged() async {
        let retries = Retries()
        let answer = MLXServerGenerationEvent.content("4")
        let spliced = InklingAutoCallRetry.splice(first: Self.events([Self.heartbeat, answer]),
            retryable: InklingAutoCallRetry.isRetryable) {
            retries.record()
            return Self.events([])
        }
        let (events, error) = await Self.collect(spliced)
        #expect(error == nil)
        #expect(retries.value == 0)
        #expect(events == [Self.heartbeat, answer])
    }

    // MARK: - The retry's request

    /// The same messages and tools, so the prompt renders as before; the call
    /// framed as `required` over the declared tools.
    @Test func theRetryKeepsThePromptAndFramesTheCall() throws {
        var auto = try F.prepared("auto", parallel: false)
        auto.validatesAutoCallsBeforeStart = true
        auto.clientStreams = true
        let forced = try #require(InklingAutoCallRetry.forced(auto))
        #expect(forced.mode == .required && forced.requiresToolCall)
        #expect(forced.messages.map(\.role) == auto.messages.map(\.role))
        #expect(forced.messages.count == auto.messages.count)
        #expect(forced.tools?.map(\.function.name) == auto.tools?.map(\.function.name))
        #expect(forced.compiledTools?.map(\.name) == ["get_current_weather", "calculate"])
        #expect(forced.allowedToolNames == auto.allowedToolNames)
        #expect(!forced.allowsParallelCalls)
        #expect(forced.validatesAutoCallsBeforeStart && forced.clientStreams)
        // A request sent as `required` carries a forcing instruction in its
        // messages; the retry keeps the request's own.
        let required = try F.prepared("required", parallel: false)
        #expect(required.messages.count > auto.messages.count)
        // Only an `auto` choice with tools is converted.
        #expect(InklingAutoCallRetry.forced(required) == nil)
        #expect(InklingAutoCallRetry.forced(try F.prepared("none")) == nil)
    }

    @Test func onlyAnInklingAutoRequestWithToolsIsRetried() throws {
        let type = "inkling2_loop"
        let request = try Self.request()
        let auto = try ToolChoicePromptPolicy.prepare(request, modelType: type)
        func admits(_ prepared: ToolChoicePromptPolicy.Prepared, _ request: OpenAIChatCompletionRequest,
                    modelType: String = type, logprobs: Bool = false, enabled: Bool = true,
                    forcedCalls: Bool = true) -> Bool {
            InklingAutoCallRetry.admits(prepared: prepared, request: request, modelType: modelType,
                logprobs: logprobs, enabled: enabled, forcedCalls: forcedCalls)
        }
        #expect(admits(auto, request))
        #expect(!admits(auto, request, enabled: false))
        #expect(!admits(auto, request, forcedCalls: false))
        #expect(!admits(auto, request, logprobs: true))
        #expect(!admits(auto, request, modelType: "gpt_oss"))
        let json = try Self.request(json: true)
        #expect(!admits(try ToolChoicePromptPolicy.prepare(json, modelType: type), json))
        let required = try Self.request("required")
        #expect(!admits(try ToolChoicePromptPolicy.prepare(required, modelType: type), required))
    }

    // MARK: - Usage

    /// What the refused attempt recorded on the request's usage signal is
    /// dropped before the retry; the retry's own records land as on any request.
    @Test func theRefusedAttemptsUsageIsDropped() async {
        let usage = EngineV2RequestUsageSignal()
        usage.record(matchedStopSequence: "END")
        usage.recordAnswerFinished()
        usage.recordToolCalls(ToolCallTally(returned: 1, breakingDeclaration: 1))
        usage.recordWithheldReasoning("a thought")
        await usage.awaitEarlierAttempt()
        usage.discardFailedAttemptOutput()
        #expect(usage.matchedStopSequence == nil)
        #expect(!usage.answerFinished)
        #expect(usage.toolCalls == nil)
        #expect(!usage.hasWithheldReasoning)
        usage.recordToolCalls(ToolCallTally(returned: 1, breakingDeclaration: 0))
        usage.recordWithheldReasoning("the retry's thought")
        #expect(usage.toolCalls == ToolCallTally(returned: 1, breakingDeclaration: 0))
        #expect(usage.withheldReasoning == "the retry's thought")
    }

    @Test("`DARKBLOOM_INKLING_AUTO_CALL_RETRY` is off unless set on; it reaches the launchd daemon")
    func theSwitch() {
        for value in [nil, "", "0", "off", "false", "no", "maybe"] as [String?] {
            #expect(!InklingAutoCallRetry.isEnabled(value), "\(String(describing: value))")
        }
        for value in ["1", "on", "true", "yes", " Yes "] {
            #expect(InklingAutoCallRetry.isEnabled(value), "\(value)")
        }
        let key = InklingAutoCallRetry.environmentKey
        #expect(key == "DARKBLOOM_INKLING_AUTO_CALL_RETRY")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
    }
}
