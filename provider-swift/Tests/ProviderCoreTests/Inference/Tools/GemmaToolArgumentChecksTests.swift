// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A Gemma 4 request's tool-call checks assert a string's `format` and a
/// non-literal `pattern` as OpenRouter's validator does, whatever
/// `DARKBLOOM_TOOL_ARGUMENT_FORMATS` and `DARKBLOOM_TOOL_PATTERN_REGEX` say
/// (`GemmaToolArgumentChecks`), as Qwen4-35B-A3B's do
/// (`Qwen4ToolArgumentChecksTests`). Other models keep their own rule.
// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Gemma tool arguments: format and pattern asserted as the listing's validator does", .toolCallSchemaGuardOff)
struct GemmaToolArgumentChecksTests {
    /// One tool `book` with one required string property `v`. `auto` calls are
    /// checked before the response starts, as on the coordinator path
    /// (`GemmaAutoCallCheck`); `strict` keeps a call checked after it too.
    static func prepared(
        modelType: String = "gemma4", property: String, strict: Bool = false
    ) throws -> (ToolChoicePromptPolicy.Prepared, OpenAIChatCompletionRequest) {
        let strictField = strict ? #","strict":true"# : ""
        let tools = #","tools":[{"type":"function","function":{"name":"book""# + strictField
            + #","parameters":{"type":"object","properties":{"v":"# + property + #"},"required":["v"]}}}]"#
        let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"tool_choice":"auto","messages":[{"role":"user","content":"Book it."}]"#
            + tools + "}"
        var request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        request.streamToolCallDeltas = true
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
        prepared.clientStreams = true
        prepared.validatesAutoCallsBeforeStart = true
        return (prepared, request)
    }

    static let dateProperty = #"{"type":"string","format":"date"}"#
    /// In `JSPatternRegex`'s subset (`JSPatternRegexTests`: `^[a-z]+$`); not a literal pattern.
    static let lowercaseProperty = #"{"type":"string","pattern":"^[a-z]+$"}"#

    static func call(_ value: String) -> ToolCall {
        ToolCall(function: .init(name: "book", arguments: ["v": .string(value)]))
    }

    // MARK: what the global switches leave unchecked

    /// A bare Gemma 4 `auto` call's `format` is asserted before the response
    /// starts with `DARKBLOOM_TOOL_ARGUMENT_FORMATS` off.
    @Test(arguments: ["gemma4", "gemma4_text"])
    func aGemmaCallWithABadDateIsRefusedWithTheGlobalFormatSwitchOff(modelType: String) throws {
        let (prepared, _) = try Self.prepared(modelType: modelType, property: Self.dateProperty)
        #expect(prepared.assertsArgumentFormats)
        ToolConstraintValidation.$checksFormats.withValue(false) {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
            }
        }
    }

    /// A bare Gemma 4 `auto` call's non-literal `pattern` is decided with
    /// `DARKBLOOM_TOOL_PATTERN_REGEX` off.
    @Test func aGemmaCallBreakingANonLiteralPatternIsRefusedWithTheRegexSwitchOff() throws {
        let (prepared, _) = try Self.prepared(property: Self.lowercaseProperty)
        JSPatternRegex.$override.withValue(false) {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([Self.call("abc1")], prepared: prepared, responseStarted: false)
            }
        }
    }

    /// A `strict` call is held to its format too.
    @Test func aStrictGemmaCallWithABadDateIsRefused() throws {
        let (prepared, _) = try Self.prepared(property: Self.dateProperty, strict: true)
        ToolConstraintValidation.$checksFormats.withValue(false) {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
            }
        }
    }

    /// The telemetry count of calls returned as generated sees a Gemma 4 bad
    /// format, as the listing would count it.
    @Test func aGemmaBadDateReturnedAsGeneratedBreaksItsDeclaration() throws {
        let (prepared, _) = try Self.prepared(property: Self.dateProperty)
        ToolConstraintValidation.$checksFormats.withValue(false) {
            #expect(ToolConstraintValidation.breaksDeclaration(Self.call("next Tuesday"), prepared: prepared))
        }
    }

    // MARK: the refusal and the same-Mac retry (paired)

    /// The forwarder over a scripted Gemma 4 output on the checked `auto` path:
    /// the calls the client receives, whether any content left, and the error
    /// that ended it.
    static func serve(_ text: [String], property: String) async throws
        -> (calls: [ToolCall], content: String, error: (any Error)?)
    {
        let (prepared, request) = try Self.prepared(property: property)
        let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "gemma4", streamToolCalls: true)
        let upstream = AsyncStream<GenerationEvent>.makeStream()
        for chunk in text { upstream.continuation.yield(.chunk(chunk)) }
        upstream.continuation.yield(.info(promptTokens: 9, completionTokens: 12, tokensPerSecond: 0,
            finishReason: nil))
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

    /// A Gemma 4 `auto` call whose schema carries `format: date` and whose
    /// value misses it: refused as model noncompliance with nothing sent (the
    /// coordinator's 422 `tool_noncompliance`), with no argument text in the
    /// refusal. Gemma's tool grammar holds no `format`, so no same-Mac retry
    /// can start: the coordinator tries another Mac.
    @Test func aBareCallMissingItsDateFormatIsRefusedAndNotRetriedOnTheSameMac() async throws {
        let missing = #"<|tool_call>call:book{v:<|"|>next Tuesday<|"|>}<tool_call|>"#
        let refused = try await ToolConstraintValidation.$checksFormats.withValue(false) {
            try await Self.serve([missing], property: Self.dateProperty)
        }
        #expect(refused.calls.isEmpty && refused.content.isEmpty)
        guard case .toolChoiceViolation? = refused.error as? MultiModelBatchSchedulerEngineError else {
            Issue.record("expected a tool_choice violation, got \(String(describing: refused.error))"); return
        }
        #expect(InklingAutoCallRetry.isRetryable(try #require(refused.error)))
        #expect(!String(describing: try #require(refused.error)).contains("next Tuesday"))
        let (prepared, request) = try Self.prepared(property: Self.dateProperty)
        #expect(InklingAutoCallRetry.forced(prepared) == nil, "no compiled form for a format")
        #expect(!GemmaAutoCallRetry.admits(prepared: prepared, request: request, modelType: "gemma4",
            logprobs: false, enabled: true, checked: true))

        let valid = #"<|tool_call>call:book{v:<|"|>2026-12-11<|"|>}<tool_call|>"#
        let served = try await ToolConstraintValidation.$checksFormats.withValue(false) {
            try await Self.serve([valid], property: Self.dateProperty)
        }
        #expect(served.error == nil)
        #expect(served.calls == [Self.call("2026-12-11")])
    }

    /// The pair: a type miss on a schema Gemma's grammar CAN hold is refused
    /// the same way and IS admitted to the same-Mac retry.
    @Test func aCompilableTypeMissIsRefusedAndRetriedOnTheSameMac() async throws {
        let request = try GemmaAutoCallCheckTests.request()
        let prepared = try GemmaAutoCallCheckTests.prepared(request, checked: true)
        let typeMiss = #"<|tool_call>call:get_weather{location:<|"|>Paris<|"|>,days:<|"|>three<|"|>}<tool_call|>"#
        let refused = try await GemmaAutoCallCheckTests.serve([typeMiss], checked: true)
        #expect(refused.calls.isEmpty && refused.content.isEmpty)
        guard case .toolChoiceViolation? = refused.error as? MultiModelBatchSchedulerEngineError else {
            Issue.record("expected a tool_choice violation, got \(String(describing: refused.error))"); return
        }
        #expect(InklingAutoCallRetry.isRetryable(try #require(refused.error)))
        #expect(try #require(InklingAutoCallRetry.forced(prepared)).compiledTools?.isEmpty == false)
        #expect(GemmaAutoCallRetry.admits(prepared: prepared, request: request, modelType: "gemma4",
            logprobs: false, enabled: true, checked: true))
    }

    // MARK: controls

    @Test func aGemmaCallWithinItsFormatAndPatternPasses() throws {
        let (dated, _) = try Self.prepared(property: Self.dateProperty)
        let (patterned, _) = try Self.prepared(property: Self.lowercaseProperty)
        try ToolConstraintValidation.$checksFormats.withValue(false) {
            try ToolConstraintValidation.validate([Self.call("2026-12-11")], prepared: dated, responseStarted: false)
        }
        try JSPatternRegex.$override.withValue(false) {
            try ToolConstraintValidation.validate([Self.call("abc")], prepared: patterned, responseStarted: false)
        }
    }

    /// Once the response started, an `auto` call leaves as generated, as before.
    @Test func aGemmaAutoCallAfterTheResponseStartedLeavesAsGenerated() throws {
        let (prepared, _) = try Self.prepared(property: Self.dateProperty)
        try ToolConstraintValidation.$checksFormats.withValue(false) {
            try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: true)
        }
    }

    /// No argument text in the refusal: the reason code only.
    @Test func theRefusalCarriesNoArgumentText() throws {
        let (prepared, _) = try Self.prepared(property: Self.dateProperty)
        do {
            try ToolConstraintValidation.$checksFormats.withValue(false) {
                try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
            }
            Issue.record("expected a refusal")
        } catch {
            #expect(!String(describing: error).contains("next Tuesday"))
        }
    }

    // MARK: the switch

    @Test func theSwitchIsOnUnlessTurnedOffAndReachesTheLaunchdJob() {
        let key = GemmaToolArgumentChecks.environmentKey
        #expect(key == "DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"])[key] == "0")
        for (raw, on) in [(nil, true), ("", true), ("1", true), (" On ", true), ("0", false), ("off", false),
                          (" FALSE ", false), ("no", false)] as [(String?, Bool)] {
            #expect(InklingToolHeartbeatHold.isEnabled(raw) == on, "\(raw ?? "unset")")
        }
        if ProcessInfo.processInfo.environment[key] == nil { #expect(GemmaToolArgumentChecks.enabled) }
        #expect(GemmaToolArgumentChecks.applies(modelType: "gemma4", enabled: true))
        #expect(GemmaToolArgumentChecks.applies(modelType: "gemma4_text", enabled: true))
        #expect(!GemmaToolArgumentChecks.applies(modelType: "gemma4", enabled: false))
        for other in ["diffusion_gemma", "qwen4_moe", "qwen3_5_moe", Inkling2ModelIdentity.modelType] as [String] {
            #expect(!GemmaToolArgumentChecks.applies(modelType: other, enabled: true), "\(other)")
        }
        #expect(!GemmaToolArgumentChecks.applies(modelType: nil, enabled: true))
    }

    /// Switched off, a Gemma 4 request is checked exactly as in 0.10.25: the two global switches decide.
    @Test func switchedOffAGemmaRequestIsCheckedAsBefore() throws {
        try GemmaToolArgumentChecks.$enabled.withValue(false) {
            let (prepared, _) = try Self.prepared(property: Self.dateProperty)
            #expect(!prepared.assertsArgumentFormats)
            try ToolConstraintValidation.$checksFormats.withValue(false) {
                try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
            }
            ToolConstraintValidation.$checksFormats.withValue(true) {
                #expect(throws: (any Error).self) {
                    try ToolConstraintValidation.validate([Self.call("next Tuesday")], prepared: prepared, responseStarted: false)
                }
            }
        }
    }
}
