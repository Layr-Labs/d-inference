// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

// Pins the pre-guard rules (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`, the rollback);
// `ToolCallSchemaGuardTests` covers the default (TC).
@Suite("Inkling emitted calls after visible reasoning", .toolCallSchemaGuardOff)
struct InklingToolDeliveryTests {
    typealias Fixture = Inkling2ToolStreamRouterTests

    static let key = "DARKBLOOM_INKLING_VALIDATE_EVERY_AUTO_CALL"
    // Original declares an integer where the rendered argument is a string.
    static let original = Fixture.tools.replacingOccurrences(of: #""location":{"type":"string"}"#,
        with: ##""location":{"$ref":"#/$defs/count"}"##)
        .replacingOccurrences(of: #""required":["location"]"#,
            with: #""$defs":{"count":{"type":"integer"}},"required":["location"]"#)
    static let good = Fixture.call.replacingOccurrences(of: #""Paris""#, with: "7")

    static func policy(_ request: OpenAIChatCompletionRequest, retry: Bool = false, enabled: Bool = true,
                       primary: Bool = true, original: String? = original, modelType: String = Fixture.type)
        throws -> ToolChoicePromptPolicy.Prepared {
        var controls = ChatTemplateControls()
        if let original {
            controls.rawMiMoTools = try JSONDecoder().decode(MiMoV26ToolEvidence.self,
                from: Data(("{\"tools\":" + original + "}").utf8))
        }
        var switches: Set<String> = [InklingForcedToolCalls.environmentKey]
        if enabled { switches.insert(key) }
        if primary { switches.insert(InklingAutoCallCheck.environmentKey) }
        var prepared = try MultiModelBatchSchedulerEngine.servingToolPolicy(
            request, modelType: modelType, controls: controls, allowInternalSchemaMetadata: false,
            glm5PairPostValidation: false, attempt: retry ? .retry : nil, switches: switches)
        prepared.strictCallsAsGenerated = true
        return prepared
    }

    private struct Engine: MLXServerEngine {
        let frame: String
        let deltas: Bool
        var forcedRetry = false
        var enabled = true
        var coalesced = false
        var withThought = true

        func availableModels() async throws -> [MLXServerModel] { [] }
        func tokenize(_ request: TokenizeRequest) async throws -> TokenizeResponse { .init(tokens: []) }
        func detokenize(_ request: DetokenizeRequest) async throws -> DetokenizeResponse { .init(text: "") }
        func applyTemplate(_ request: ApplyTemplateRequest) async throws -> TokenizeResponse { .init(tokens: []) }

        func streamChatCompletion(request: OpenAIChatCompletionRequest) async throws
            -> AsyncThrowingStream<MLXServerGenerationEvent, Error>
        {
            let prepared = try InklingToolDeliveryTests.policy(request, retry: forcedRetry, enabled: enabled)
            let upstream = AsyncStream<GenerationEvent> { continuation in
                if withThought { continuation.yield(.chunk(Fixture.thought)) }
                if coalesced { continuation.yield(.chunk(frame)) }
                else { for ch in frame { continuation.yield(.chunk(String(ch))) } }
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
        let valid = Self.good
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

    @Test(arguments: [true, false])
    func validFirstCallRemainsVisibleWhenALaterFrameFails(coalesced: Bool) async throws {
        let (request, _) = try Fixture.prepared()
        let service = MLXOpenAIService(engine: Engine(frame: Self.good + Fixture.call, deltas: true, coalesced: coalesced))
        var chunks: [ProviderLoop.StreamChunkExtract] = []
        for try await frame in try await service.streamChatCompletionFrames(request: request, frameGenerationErrors: true) {
            if let chunk = ProviderLoop.parseStreamChunk(frame) { chunks.append(chunk) }
        }
        #expect(chunks.flatMap { $0.toolCallsDelta ?? [] }.compactMap { $0.function?.name } == ["get_weather"])
        #expect(chunks.compactMap(\.finishReason) == ["error"])
    }

    @Test func collectedCallsRespectTheSameDeclaration() async throws {
        let (request, _) = try Fixture.prepared(clientStreams: false)
        let response = try await MLXOpenAIService(engine: Engine(frame: Self.good, deltas: false))
            .createChatCompletion(request: request)
        #expect(response.choices.first?.finishReason == "tool_calls")
        let tool = try #require(response.choices.first?.message.toolCalls?.first)
        #expect(tool.function.name == "get_weather")
        #expect(try JSONDecoder().decode([String: Int].self, from: Data(tool.function.arguments.utf8)) == ["location": 7])
        do {
            _ = try await MLXOpenAIService(engine: Engine(frame: Fixture.call, deltas: false))
                .createChatCompletion(request: request)
            Issue.record("collected invalid call")
        } catch let MultiModelBatchSchedulerEngineError.toolChoiceViolation(message) {
            #expect(message == ToolNoncomplianceCheck.schemaViolation)
        }
    }

    @Test func optInRespectsTheExistingPrimaryKill() throws {
        let (request, _) = try Fixture.prepared()
        #expect(LaunchAgent.passthroughEnvironment(from: [Self.key: "1"])[Self.key] == "1")
        let invalid = InklingAutoCallCheckTests.call("get_weather", ["location": .string("Paris")])
        for p in [try Self.policy(request, enabled: false), try Self.policy(request, primary: false),
                  try Self.policy(request, modelType: "qwen3_5_moe"), try Self.policy(request, modelType: "gemma4")] {
            try ToolConstraintValidation.validate([invalid], prepared: p, responseStarted: true)
        }
        let unknown = InklingAutoCallCheckTests.call("missing", [:])
        let unresolved = Self.original.replacingOccurrences(of: "#/$defs/count", with: "#/$defs/missing")
        for p in [try Self.policy(request, original: nil), try Self.policy(request, original: unresolved)] {
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([unknown], prepared: p, responseStarted: true)
            }
        }
    }

    @Test func theSamplerCanProduceTheUsefulCallOnBothAttempts() throws {
        typealias Auto = InklingAutoToolConstraintTests
        typealias T = InklingByteTestTokenizer
        let (request, _) = try Fixture.prepared()
        let prompt = T.tokens("<|message_user|><|content_text|>hi<|end_message|>")
        let auto = try #require(InklingAutoToolGrammar.constraint(
            prepared: Self.policy(request), request: request, tokenizer: TokenizerHandle(T()),
            maxTokens: 4096, stopTokenIDs: T.stops, promptTokens: prompt, logprobs: false,
            runsTokenConstraints: true, thoughtBudget: false, freeArguments: false, widens: false, bounds: false))
        let retry = try InklingForcedToolConstraint.make(prepared: Self.policy(request, retry: true),
            tokenizer: TokenizerHandle(T()), maxTokens: 4096, stopTokenIDs: T.stops, promptTokens: prompt)
        #expect(Auto.walk(Self.good + Auto.end, auto) == -1)
        #expect(Auto.walk(Fixture.call + Auto.end, auto) == nil)
        #expect(Auto.walk(Auto.answer("No call needed.") + Auto.end, auto) == -1)
        #expect(InklingForcedToolCallTests.walk(Self.good + Auto.end, retry) == -1)
        #expect(InklingForcedToolCallTests.walk(Fixture.call + Auto.end, retry) == nil)
    }
}

extension InklingToolDeliveryTests {
    @Test func capturedBeforeIngressRepairCompilesBothAttempts() throws {
        let body = Data((#"{"model":"thinkingmachines/Inkling-2-Mini","stream":true,"messages":[{"role":"user","content":"test"}],"tools":"# + Self.original + "}").utf8)
        let inbound = try ProviderLoop.decodeInboundChatRequest(body)
        let controls = inbound.extensions.templateControls
        #expect(controls.declaredTools != nil)
        #expect(inbound.request.tools != controls.declaredTools)
        let keys: Set<String> = [Self.key, InklingAutoCallCheck.environmentKey, InklingForcedToolCalls.environmentKey]
        for retry in [true, false] {
            let prepared = try MultiModelBatchSchedulerEngine.servingToolPolicy(
                inbound.request, modelType: Fixture.type, controls: controls, allowInternalSchemaMetadata: false,
                glm5PairPostValidation: false, attempt: retry ? .retry : nil, switches: keys)
            let bad = InklingAutoCallCheckTests.call("get_weather", ["location": .string("7")])
            let good = InklingAutoCallCheckTests.call("get_weather", ["location": .int(7)])
            try ToolConstraintValidation.validate([good], prepared: prepared, responseStarted: true)
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([bad], prepared: prepared, responseStarted: true)
            }
            #expect(prepared.tools == inbound.request.tools)
        }
    }

    @Test func exactNamesEvenIfSwiftEqualityWouldAcceptThem() throws {
        var (request, _) = try Fixture.prepared()
        let names = Fixture.tools.replacingOccurrences(of: "get_weather", with: "K")
        request.tools = try JSONDecoder().decode([OpenAITool].self, from: Data(names.utf8))
        let prepared = try Self.policy(request, original: names)
        let args = ["location": MLXLMCommon.JSONValue.string("Paris")]
        try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("K", args)], prepared: prepared,
                                              responseStarted: true)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("\u{212A}", args)],
                prepared: prepared, responseStarted: true)
        }
    }

    @Test func checksRequiredTypesBoundsAndClosedObjectsWithoutDroppingValidNulls() throws {
        let (request, _) = try Fixture.prepared()
        let schema = Self.original.replacingOccurrences(of: #""count":{"type":"integer"}"#,
            with: #""count":{"type":["integer","null"],"minimum":1,"maximum":10}"#)
            .replacingOccurrences(of: #""required":["location"]"#,
                with: #""required":["location"],"additionalProperties":false"#)
        let valid: [[String: MLXLMCommon.JSONValue]] = [
            ["location": .int(1)], ["location": .int(10)], ["location": .null]]
        let invalid: [[String: MLXLMCommon.JSONValue]] = [
            [:], ["location": .int(0)], ["location": .int(11)], ["location": .bool(true)],
            ["location": .string("7")], ["location": .int(1), "other": .string("unexpected")]]
        let prepared = try Self.policy(request, original: schema)
        for started in [true, false] {
            for args in valid {
                try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", args)],
                    prepared: prepared, responseStarted: started)
            }
            for args in invalid {
                #expect(throws: (any Error).self) {
                    try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", args)],
                        prepared: prepared, responseStarted: started)
                }
            }
        }
    }

    @Test func unresolvedAndScopedReferencesDeclineForcedResampling() throws {
        let (request, _) = try Fixture.prepared()
        // Character splitting can select the literal slash-bearing decoy.
        for key in ["\u{301}x", ""] {
            let raw = Self.original.replacingOccurrences(of: "#/$defs/count", with: "#/$defs/" + key)
                .replacingOccurrences(of: #""count":"#, with: "\"" + key + "\":")
                .replacingOccurrences(of: #""$defs":"#,
                    with: "\"$defs/" + key + "\":{\"type\":\"string\"},\"$defs\":")
            let policy = try Self.policy(request, original: raw)
            let tools = try #require(InklingAutoCallCheck.grammarTools(policy))
            let weather = try #require(tools.first { $0.function.name == "get_weather" })
            guard case .object(let root)? = weather.function.parameters,
                  case .object(let properties)? = root["properties"],
                  case .object(let location)? = properties["location"] else {
                Issue.record("Expected resolved weather parameters")
                return
            }
            #expect(location["type"] == .string("integer"))
            let valid = InklingAutoCallCheckTests.call("get_weather", ["location": .int(7)])
            try ToolConstraintValidation.validate([valid], prepared: policy, responseStarted: true)
            #expect(throws: (any Error).self) {
                let decoy = InklingAutoCallCheckTests.call("get_weather", ["location": .string("wrong")])
                try ToolConstraintValidation.validate([decoy], prepared: policy, responseStarted: true)
            }
        }
        // Both spellings used to find the same key. Only the second escapes both tildes.
        let call = InklingAutoCallCheckTests.call("get_weather", ["location": .int(7)])
        for (token, key, valid) in [("~~01", "~~1", false), ("~0~01", "~~1", true),
                                    ("~1", "/", true), ("~", "~", false), ("~2", "~2", false)] {
            let tools = Self.original.replacingOccurrences(of: "#/$defs/count", with: "#/$defs/" + token)
                .replacingOccurrences(of: "\"count\":", with: "\"" + key + "\":")
            let policy = try Self.policy(request, original: tools)
            #expect((InklingAutoCallCheck.grammarTools(policy) != nil) == valid)
            if valid {
                try ToolConstraintValidation.validate([call], prepared: policy, responseStarted: true)
            } else {
                #expect(throws: (any Error).self) {
                    try ToolConstraintValidation.validate([call], prepared: policy, responseStarted: true)
                }
            }
        }
        for raw in [Self.original.replacingOccurrences(of: "#/$defs/count", with: "#/$defs/absent"),
                    Self.original.replacingOccurrences(of: "#/$defs/count", with: "other.json#/foo"),
                    Self.original.replacingOccurrences(of: #""$defs":"#, with: #""$id":"alt","$defs":"#)] {
            let prepared = try Self.policy(request, original: raw)
            #expect(InklingAutoCallRetry.forced(prepared) == nil)
        }
    }

    @Test func messageSlicingPreservesUTF8AtEverySplit() throws {
        let s = Fixture.thought + Self.good + "<|message_model|><|content_text|>é🎵<|end_message|>\u{301}" + Fixture.call
        for i in s.unicodeScalars.indices {
            var result = ""
            for part in [s.unicodeScalars[..<i], s.unicodeScalars[i...]] {
                NativeToolStreamRouter.forEachInklingMessageSlice(String(part)) { result += $0 }
            }
            #expect(result.utf8.elementsEqual(s.utf8))
        }
    }

    @Test func messageSlicingIgnoresProperSuffixesAndSlicesCompleteBoundaries() {
        func slices(_ text: String) -> [String] {
            var parts: [String] = []
            NativeToolStreamRouter.forEachInklingMessageSlice(text) { parts.append($0) }
            return parts
        }
        for prefix in ["> quoted answer", "|> x", "message|> x", "|end_message|> x"] {
            #expect(slices(prefix) == [prefix])
        }
        #expect(slices(Fixture.thought) == [Fixture.thought])
        #expect(slices(Fixture.thought + Self.good + Fixture.call) == [Fixture.thought, Self.good, Fixture.call])
        #expect(slices("<|end_message|>> quoted answer") == ["<|end_message|>", "> quoted answer"])
        let combining = "<|message_model|><|content_text|>é🎵<|end_message|>\u{301}rest"
        #expect(slices(combining) == ["<|message_model|><|content_text|>é🎵<|end_message|>", "\u{301}rest"])
    }
}

extension InklingToolDeliveryTests {
    private func validateValue(_ value: MLXLMCommon.JSONValue, in parameters: String, started: Bool = true) throws {
        let (request, _) = try Fixture.prepared()
        let tools = #"[{"type":"function","function":{"name":"get_weather","parameters":"# + parameters + "}}]"
        let p = try Self.policy(request, original: tools)
        try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", ["location": value])],
            prepared: p, responseStarted: started)
    }

    @Test func nestedResourceReferencesUseTheNearestScope() throws {
        let p = ##"""
            {"type":"object","$defs":{"T":{"type":"string"}},"properties":{"location":{
                "$id":"urn:test:child","type":"object","$defs":{"T":{"type":"integer"}},
                "properties":{"n":{"$ref":"#/$defs/T"}}}}}
            """##
        try validateValue(.object(["n": .int(7)]), in: p)
        #expect(throws: (any Error).self) {
            try validateValue(.object(["n": .string("wrong")]), in: p)
        }
    }

    @Test func optionalRecursionDoesNotEraseASiblingCheck() throws {
        let p = ##"""
            {"type":"object","$defs":{"N":{"type":"integer"}},"properties":{
                "location":{"$ref":"#/$defs/N"},"next":{"$ref":"#"}},"required":["location"]}
            """##
        try validateValue(.int(7), in: p)
        #expect(throws: (any Error).self) { try validateValue(.string("wrong"), in: p) }
    }

    @Test func explicitTypesConstrainChoicesWhenOriginalsAreAvailable() throws {
        for choices in [#""enum":[7,"Paris"]"#, #""oneOf":[{"type":"integer"},{"type":"string"}]"#,
                        #""anyOf":[{"type":"integer"},{"type":"string"}]"#] {
            let prefix = #"{"type":"object","properties":{"location":{"#
            let narrowed = prefix + #""type":"integer","# + choices + "}}}"
            let open = prefix + choices + "}}}"
            for started in [false, true] {
                try validateValue(.int(7), in: narrowed, started: started)
                try validateValue(.string("Paris"), in: open, started: started)
                #expect(throws: (any Error).self) {
                    try validateValue(.string("Paris"), in: narrowed, started: started)
                }
            }
        }
    }

    @Test func inferredTypesAreNotNewRestrictionsWhenOriginalsAreMissing() throws {
        var (request, _) = try Fixture.prepared()
        let call = InklingAutoCallCheckTests.call("get_weather", ["location": .int(7)])
        for (token, valid) in [("~~01", false), ("missing", false), ("list/00", false),
                               ("list/0", true), ("~0~01", true)] {
            let raw = Self.original.replacingOccurrences(of: "#/$defs/count", with: "#/$defs/" + token)
                .replacingOccurrences(of: #""count":{"type":"integer"}"#,
                    with: #""~~1":{"type":"integer"},"list":[{"type":"integer"}]"#)
            request.tools = try JSONDecoder().decode([OpenAITool].self, from: Data(raw.utf8))
            let policy = try Self.policy(request, original: nil)
            #expect(policy.declaredTools == nil)
            for started in [false, true] {
                let accepted = (try? ToolConstraintValidation.validate([call], prepared: policy,
                    responseStarted: started)) != nil
                #expect(accepted == valid, "token \(token), started \(started)")
            }
        }
        let hints = Fixture.tools.replacingOccurrences(of: #""location":{"type":"string"}"#,
                                                      with: #""location":{"description":"Any value"}"#)
        request.tools = try JSONDecoder().decode([OpenAITool].self, from: Data(hints.utf8))
        let p = try Self.policy(request, original: nil)
        try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", ["location": .int(7)])],
            prepared: p, responseStarted: true)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("missing", [:])],
                prepared: p, responseStarted: true)
        }
    }
}

extension InklingToolDeliveryTests {
    @Test func aRefusalBeforeOutputCanRetryAndReturnOneValidCall() async throws {
        let (request, _) = try Fixture.prepared()
        let first = try await Engine(frame: Fixture.call, deltas: true, withThought: false)
            .streamChatCompletion(request: request)
        let attempts = InklingAutoCallRetryTests.Retries()
        let stream = InklingAutoCallRetry.splice(first: first, retryable: InklingAutoCallRetry.isRetryable) {
            attempts.record()
            return try await Engine(frame: Self.good, deltas: true, forcedRetry: true, withThought: false)
                .streamChatCompletion(request: request)
        }
        let (events, error) = await InklingAutoCallRetryTests.collect(stream)
        #expect(error == nil)
        #expect(attempts.value == 1)
        let emitted = events.compactMap { event -> String? in
            if case .toolCallDelta(let delta) = event { return delta.arguments }
            return nil
        }.joined()
        #expect(try JSONDecoder().decode([String: Int].self, from: Data(emitted.utf8)) == ["location": 7])
    }
}

extension InklingToolDeliveryTests {
    @Test func authoredTypeBesideReferenceRestrictsTheTarget() throws {
        let schema = ##"""
            {"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object",
             "$defs":{"N":{"type":"number"}},"properties":{"location":{"$ref":"#/$defs/N","type":"integer"}}}
            """##
        try validateValue(.int(3), in: schema)
        #expect(throws: (any Error).self) { try validateValue(.double(1.5), in: schema) }
    }

    @Test func boundedCheckNeverAcceptsAnUncheckedTail() throws {
        let schema = #"{"properties":{"location":{"type":"array","items":{"type":"integer"}}}}"#
        try validateValue(.array([.int(7)]), in: schema)
        let values = Array(repeating: MLXLMCommon.JSONValue.int(7), count: 20_000) + [.string("wrong")]
        #expect(throws: (any Error).self) { try validateValue(.array(values), in: schema) }
    }

    @Test func doNotUseTheOuterResourceForAnIndirectChildReference() throws {
        let schema = ##"""
            {"$defs":{"T":{"type":"string"},"C":{"$id":"urn:test:child","$defs":{"T":{"type":"integer"}},
            "properties":{"n":{"$ref":"#/$defs/T"}}}},"properties":{"location":{"$ref":"#/$defs/C/properties/n"}}}
            """##
        try validateValue(.int(7), in: schema)
        #expect(throws: (any Error).self) { try validateValue(.string("bad"), in: schema) }
    }

    @Test func strictWithMissingOriginalAvoidsInferredTypes() throws {
        var (request, _) = try Fixture.prepared()
        let hints = Fixture.tools.replacingOccurrences(of: #""location":{"type":"string"}"#,
            with: #""location":{"description":"Any value"}"#)
        request.tools = try JSONDecoder().decode([OpenAITool].self, from: Data(hints.utf8))
        request.tools?[0].function.strict = true
        let p = try Self.policy(request, original: nil)
        try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", ["location": .int(7)])],
            prepared: p, responseStarted: true)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", [:])],
                prepared: p, responseStarted: true)
        }
    }
}

extension InklingToolDeliveryTests {
    @Test func capturedCallsMatchThePatternFormatAndDependencyCorpus() throws {
        typealias Cases = ToolSchemaDraft7ConformanceTests
        let examples = Cases.looserPatterns + Cases.looserKeywords + Cases.formatsLooserEitherWay
            + Cases.formatsLooserOff + Cases.agreeFormatsOn + Cases.formatsStricterOn
        let (request, _) = try Fixture.prepared()
        for example in examples {
            let value = try #require(Cases.json(example.value))
            let parameters = #"{"type":"object","properties":{"location":"# + example.schema + "}}"
            let tools = #"[{"type":"function","function":{"name":"get_weather","parameters":"# + parameters + "}}]"
            let call = InklingAutoCallCheckTests.call("get_weather", ["location": value])
            let prepared = try Self.policy(request, original: tools)
            for started in [false, true] {
                let accepted = (try? ToolConstraintValidation.validate([call], prepared: prepared,
                    responseStarted: started)) != nil
                #expect(accepted == example.openRouter, "fixture \(example.id), started \(started)")
            }
        }
    }

    @Test func aDependentNameIsOnlyRequiredIfItsTriggerAppears() throws {
        let params = #"{"type":"object","dependencies":{"location":["country"]}}"#
        let (request, _) = try Fixture.prepared()
        let tools = #"[{"type":"function","function":{"name":"get_weather","parameters":"# + params + "}}]"
        let p = try Self.policy(request, original: tools)
        for args: [String: MLXLMCommon.JSONValue] in [[:], ["location": .string("Paris"), "country": .string("FR")]] {
            try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", args)], prepared: p, responseStarted: true)
        }
        #expect(throws: (any Error).self) {
            try validateValue(.string("Paris"), in: params)
        }
    }

    @Test func retryAndInitialAttemptCheckFormatsWithoutChangingOtherModels() throws {
        let (request, _) = try Fixture.prepared()
        let raw = Fixture.tools.replacingOccurrences(of: #""location":{"type":"string"}"#,
            with: #""location":{"type":"string","format":"date"}"#)
        let p = try Self.policy(request, original: raw)
        let good = InklingAutoCallCheckTests.call("get_weather", ["location": .string("2024-02-29")])
        let bad = InklingAutoCallCheckTests.call("get_weather", ["location": .string("2025-02-29")])
        // The grammar subset can decline an unsupported format. When it does,
        // exercise the postcondition of a sampler-forced retry directly.
        var retry = try Self.policy(request, retry: true)
        retry.declaredTools = p.declaredTools
        for prepared in [p, retry] {
            try ToolConstraintValidation.validate([good], prepared: prepared, responseStarted: true)
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([bad], prepared: prepared, responseStarted: true)
            }
        }
        for legacy in [try Self.policy(request, enabled: false, original: raw),
                       try Self.policy(request, original: raw, modelType: "gemma4")] {
            try ToolConstraintValidation.validate([bad], prepared: legacy, responseStarted: true)
        }
    }
}

extension InklingToolDeliveryTests {
    @Test func aDraftSevenReferenceDoesNotInheritAnAdjacentRenderType() throws {
        for dialect in ["", ##""$schema":"http://json-schema.org/draft-07/schema#","##] {
            let schema = "{" + dialect + ##""definitions":{"N":{"type":"integer"}},"properties":{"location":{"$ref":"#/definitions/N","type":"string"}}}"##
            try validateValue(.int(7), in: schema)
            #expect(throws: (any Error).self) { try validateValue(.string("wrong"), in: schema) }
        }
    }

    @Test func aPassingAlternativeDoesNotDependOnOrder() throws {
        var value = MLXLMCommon.JSONValue.object([:])
        for _ in 0..<18 { value = .object(["next": value]) }
        let recursive = ##"{"$ref":"#/$defs/R"}"##
        let simple = #"{"type":"object"}"#
        for options in [recursive + "," + simple, simple + "," + recursive] {
            let schema = ##"{"$defs":{"R":{"type":"object","properties":{"next":{"$ref":"#/$defs/R"}}}},"properties":{"location":{"anyOf":["## + options + "]}}}"
            try validateValue(value, in: schema)
        }
    }

    @Test func aShortEnumSearchOnlySpendsItsActualComparisons() throws {
        let options = (0..<128).map(String.init).joined(separator: ",")
        let schema = #"{"properties":{"location":{"type":"array","items":{"enum":["# + options + "]}}}}"
        try validateValue(.array(Array(repeating: .int(0), count: 156)), in: schema)
        #expect(throws: (any Error).self) { try validateValue(.array([.int(128)]), in: schema) }
    }

    @Test func unrestrictedValuesDoNotForceAStringGrammar() throws {
        let (request, _) = try Fixture.prepared()
        let raw = Fixture.tools.replacingOccurrences(of: #""location":{"type":"string"}"#,
            with: #""location":{"description":"Any value"}"#)
        let prepared = try Self.policy(request, original: raw)
        #expect(InklingAutoCallRetry.forced(prepared) == nil)
        try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("get_weather", ["location": .int(7)])],
            prepared: prepared, responseStarted: true)
    }
}

extension InklingToolDeliveryTests {
    @Test func aFreeToolKeepsItsNameAndTheOtherToolsKeepTheirTypes() throws {
        typealias Auto = InklingAutoToolConstraintTests
        typealias T = InklingByteTestTokenizer
        let (request, _) = try Fixture.prepared()
        let mixed = Self.original.replacingOccurrences(of: #""content":{"type":"string"}"#,
            with: #""content":{"description":"Any JSON value"}"#)
        let prepared = try Self.policy(request, original: mixed)
        func make(_ frees: Bool) -> InklingAutoToolConstraint? {
            InklingAutoToolGrammar.constraint(prepared: prepared, request: request, tokenizer: TokenizerHandle(T()),
                maxTokens: 4096, stopTokenIDs: T.stops, promptTokens: T.tokens("<|message_user|><|content_text|>hi<|end_message|>"),
                logprobs: false, runsTokenConstraints: true, thoughtBudget: false,
                freeArguments: frees, widens: false, bounds: false)
        }
        #expect(make(false) == nil)
        #expect(InklingAutoCallRetry.forced(prepared) == nil)
        let grammar = try #require(make(true))
        let write = InklingForcedToolCallTests.call("write_file",
            #"{"name":"write_file","args":{"path":"x","content":7}}"#)
        #expect(Auto.walk(write + Auto.end, grammar) == -1)
        #expect(Auto.walk(Self.good + Auto.end, grammar) == -1)
        #expect(Auto.walk(Fixture.call + Auto.end, grammar) == nil)
        #expect(Auto.walk(write.replacingOccurrences(of: "write_file", with: "missing") + Auto.end, grammar) == nil)
        #expect(Auto.walk(Auto.answer("No tool needed") + Auto.end, grammar) == -1)
        try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("write_file",
            ["path": .string("x"), "content": .int(7)])], prepared: prepared, responseStarted: true)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([InklingAutoCallCheckTests.call("write_file", ["content": .int(7)])],
                prepared: prepared, responseStarted: true)
        }
    }

    @Test func anUnresolvedReferenceCannotCertifyAnArgument() throws {
        for target in ["type", "items", "default"] {
            let schema = ##"{"type":"object","items":[],"default":null,"properties":{"location":{"$ref":"#/\##(target)"}}}"##
            #expect(throws: (any Error).self) { try validateValue(.int(7), in: schema) }
            let alternative = ##"{"type":"object","items":[],"default":null,"properties":{"location":{"anyOf":[{"$ref":"#/\##(target)"},{"type":"integer"}]}}}"##
            try validateValue(.int(7), in: alternative)
            #expect(throws: (any Error).self) { try validateValue(.string("wrong"), in: alternative) }
        }
        for ref in ["#/$defs/unavailable", "https://example.invalid/s.json", "#/bad~9"] {
            let schema = #"{"properties":{"location":{"$ref":""# + ref + #""}}}"#
            #expect(throws: (any Error).self) { try validateValue(.int(7), in: schema) }
        }
    }
}

extension InklingToolDeliveryTests {
    @Test func nestedResourceInheritsTheDialectUnlessItDeclaresItsOwn() throws {
        let schema = ##"""
            {"$schema":"https://json-schema.org/draft/2020-12/schema",
             "$defs":{"N":{"type":"string"},"C":{"$id":"urn:test:child",
               "$defs":{"N":{"type":"number"}},"properties":{"n":{"$ref":"#/$defs/N","type":"integer"}}}},
             "properties":{"location":{"$ref":"#/$defs/C"}}}
            """##
        let draftSeven = schema.replacingOccurrences(of: #""$id":"urn:test:child""#,
            with: ##""$id":"urn:test:child","$schema":"http://json-schema.org/draft-07/schema#""##)
        let fraction = MLXLMCommon.JSONValue.object(["n": .double(1.5)])
        try validateValue(.object(["n": .int(7)]), in: schema)
        #expect(throws: (any Error).self) { try validateValue(fraction, in: schema) }
        try validateValue(fraction, in: draftSeven)
        let indirect = schema.replacingOccurrences(of: "#/$defs/C", with: "#/$defs/C/properties/n")
        #expect(throws: (any Error).self) { try validateValue(.double(1.5), in: indirect) }
    }

    @Test func passingAlternativeDiscardsOnlyItsOwnIncompleteBranches() throws {
        var value = MLXLMCommon.JSONValue.object([:])
        for _ in 0..<18 { value = .object(["next": value]) }
        let recursive = ##"{"$ref":"#/$defs/R"}"##
        let simple = #"{"type":"object"}"#
        for options in [recursive + "," + simple, simple + "," + recursive] {
            let schema = ##"""
                {"$defs":{"R":{"type":"object","properties":{"next":{"$ref":"#/$defs/R"}}}},
                 "unevaluatedProperties":true,"properties":{"location":{"anyOf":[\##(options)]}}}
                """##
            try validateValue(value, in: schema)
            let required = schema.replacingOccurrences(of: #""unevaluatedProperties":true"#,
                with: ##""allOf":[{"$ref":"#/$defs/missing"}]"##)
            #expect(throws: (any Error).self) { try validateValue(value, in: required) }
        }
    }

    @Test func modernRenderedAliasesDoNotConsumeStructuralDepth() throws {
        func parameters(hops: Int) -> String {
            var definitions = [#""N0":{"type":"integer"}"#]
            for index in 1..<hops {
                definitions.append(##""N\##(index)":{"$ref":"#/$defs/N\##(index - 1)","type":"string"}"##)
            }
            return ##"""
                {"$schema":"https://json-schema.org/draft/2020-12/schema","type":"object",
                 "$defs":{\##(definitions.joined(separator: ","))},"required":["location"],
                 "properties":{"location":{"$ref":"#/$defs/N\##(hops - 1)","type":"string"}}}
                """##
        }
        var (request, _) = try Fixture.prepared()
        let schema = parameters(hops: 12)
        let tools = #"[{"type":"function","function":{"name":"get_weather","parameters":"# + schema + "}}]"
        request.tools = try JSONDecoder().decode([OpenAITool].self, from: Data(tools.utf8))
        let rendered = try Self.policy(request, original: nil)
        #expect(rendered.declaredTools == nil)
        let integer = InklingAutoCallCheckTests.call("get_weather", ["location": .int(7)])
        let string = InklingAutoCallCheckTests.call("get_weather", ["location": .string("7")])
        for started in [false, true] {
            try ToolConstraintValidation.validate([integer], prepared: rendered, responseStarted: started)
            #expect(throws: (any Error).self) {
                try ToolConstraintValidation.validate([string], prepared: rendered, responseStarted: started)
            }
            #expect(throws: (any Error).self) { try validateValue(.int(7), in: schema, started: started) }
            // A single authored sibling must refuse independently of the depth limit.
            let short = parameters(hops: 1)
            #expect(throws: (any Error).self) { try validateValue(.int(7), in: short, started: started) }
            let compatible = short.replacingOccurrences(of: #""type":"string""#, with: #""type":"number""#)
            try validateValue(.int(7), in: compatible, started: started)
        }
    }

    @Test func localAliasesDoNotConsumeStructuralDepth() throws {
        func parameters(hops: Int) -> String {
            var definitions = [#""N0":{"type":"integer"}"#]
            for index in 1..<hops {
                definitions.append(##""N\##(index)":{"$ref":"#/$defs/N\##(index - 1)"}"##)
            }
            return ##"""
                {"type":"object","$defs":{\##(definitions.joined(separator: ","))},
                 "properties":{"location":{"$ref":"#/$defs/N\##(hops - 1)"}},"required":["location"]}
                """##
        }
        for hops in [12, 32] {
            let schema = parameters(hops: hops)
            try validateValue(.int(7), in: schema)
            #expect(throws: (any Error).self) { try validateValue(.string("7"), in: schema) }
        }
        #expect(throws: (any Error).self) { try validateValue(.int(7), in: parameters(hops: 33)) }
        let cycle = ##"{"$defs":{"A":{"$ref":"#/$defs/A"}},"properties":{"location":{"$ref":"#/$defs/A"}}}"##
        #expect(throws: (any Error).self) { try validateValue(.int(7), in: cycle) }
    }
}
