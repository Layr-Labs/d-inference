// Copyright © 2026 Eigen Labs.
//
// Seeded CPU-only cross-model fuzz for the O5-FUZZ families beyond Gemma 4
// and Qwen 4: Qwen 3.6/3.8 strict call grammar, Nemotron 3.5 Lightning and
// Super, Inkling 2 auto/forced calls, GLM-5.3 JSON answers, MiMo V2.6
// template/raw stream, and shared schema compile/normalization/policy for
// every served and unserved traffic model type (including Muse, DeepSeek and
// Llama, which have no ProviderCore tool grammar of their own).

import Foundation
import Jinja
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("O5 fuzz: cross-model tool-call, JSON-answer and schema families")
struct ToolCallFuzzModelFamiliesTests {
    private typealias V = MLXLMCommon.JSONValue

    static let seeds: [UInt64] = [0x5EED_1001, 0x5EED_1002]

    private static func strictToolsJSON(_ shape: FuzzShape) -> String {
        "[{\"type\":\"function\",\"function\":{\"name\":\"fuzz_tool\",\"strict\":true,"
            + "\"description\":\"fuzz\",\"parameters\":\(shape.schemaJSONText)}}]"
    }

    private static func assertValidCall(
        _ call: ToolCall, schema: MLXLMCommon.JSONValue, name: String, label: String
    ) {
        #expect(call.function.name == name, label)
        #expect(ToolConstraintValidation.satisfies(.object(call.function.arguments), jsonSchema: schema),
                "parser produced schema-invalid arguments: \(label)")
    }

    /// Compare exact UTF-8 scalar bytes, not Swift String ==, which treats
    /// precomposed and decomposed Unicode as equal.
    private static func assertStringArgument(
        _ call: ToolCall, _ key: String, bytesOf expected: String, label: String
    ) {
        guard case .string(let actual)? = call.function.arguments[key] else {
            Issue.record("missing string argument \(key): \(label)")
            return
        }
        #expect(Array(actual.utf8) == Array(expected.utf8),
                "argument \(key) changed Unicode scalar bytes: \(label)")
    }

    @Test(arguments: seeds)
    func qwen36And38StrictGrammarMatchesGeneratedSchemas(seed: UInt64) throws {
        var generator = FuzzSchemaGenerator(seed: seed)
        let models = [
            (id: "qwen3.6-35b-a3b-vl-mtp-mxfp8", type: "qwen3_5_moe"),
            (id: "EigenLabs/Qwen3.8-27B-4bit-mtp", type: "qwen3_5"),
        ]
        for model in models {
            for iteration in 0..<3 {
                let shape = generator.parameters()
                let toolsJSON = Self.strictToolsJSON(shape)
                let body = StrictToolFixture.body(tools: toolsJSON, parallel: true, maxTokens: 512, model: model.id)
                let (request, prepared) = try StrictToolFixture.prepared(body, modelType: model.type)
                let constraint = try #require(try StrictToolFixture.constraint(body, modelType: model.type))
                let value = generator.value(shape)
                let frame = FuzzSupport.qwenFrame(name: "fuzz_tool", value: value)
                let label = "\(model.id) seed \(seed) iteration \(iteration): \(frame)"
                #expect(StrictToolFixture.walk(frame, constraint) != nil,
                        "strict grammar refused a schema-valid call: \(label)")
                let calls = try StrictToolFixture.calls(
                    frame, request, prepared, modelType: model.type)
                #expect(calls.count == 1, "parser call count: \(label)")
                if let call = calls.first {
                    Self.assertValidCall(call, schema: shape.jsonSchema, name: "fuzz_tool", label: label)
                }
                if let invalid = generator.invalidValue(shape) {
                    #expect(!ToolConstraintValidation.satisfies(invalid.jsonValue, jsonSchema: shape.jsonSchema),
                            "generator emitted a schema-valid invalid value: \(model.id) seed \(seed) iteration \(iteration)")
                    let invalidFrame = FuzzSupport.qwenFrame(name: "fuzz_tool", value: invalid)
                    #expect(StrictToolFixture.walk(invalidFrame, constraint) == nil,
                            "strict grammar admitted a schema-invalid call: \(model.id) seed \(seed) iteration \(iteration)")
                }
            }
        }
    }

    @Test(arguments: seeds)
    func nemotronLightningAndSuperWalkSeededUnicodeAndRefuseInventedValues(seed: UInt64) throws {
        var rng = FuzzRNG(seed: seed)
        let values = ["plain", "caf\u{E9}", "cafe\u{301}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F600}", "two words", "A-1", "quote\"inside"]
        let lightningBody = NemotronToolFixture.body()
        let lightning = try #require(try NemotronToolFixture.constraint(lightningBody))
        let superBody = NemotronSuperToolFixture.body(image: false)
        let superConstraint = try #require(try NemotronSuperToolFixture.constraint(superBody, thinking: false))
        for iteration in 0..<6 {
            let value = rng.pick(values)
            let frame = "<tool_call>\n<function=computer>\n<parameter=action>\nscreenshot\n</parameter>\n"
                + "<parameter=text>\n\(value)\n</parameter>\n</function>\n</tool_call>\n"
            let label = "seed \(seed) iteration \(iteration) value \(value.debugDescription)"
            #expect(NemotronToolFixture.walk(frame, lightning) != nil, "Lightning grammar refused: \(label)")
            #expect(NemotronToolFixture.walk(frame, superConstraint) != nil, "Super grammar refused: \(label)")
            let lightningCalls = try NemotronToolFixture.calls(frame, lightningBody)
            #expect(lightningCalls.count == 1 && lightningCalls[0].function.name == "computer", label)
            if let call = lightningCalls.first {
                #expect(call.function.arguments["action"] == .string("screenshot"), label)
                Self.assertStringArgument(call, "text", bytesOf: value, label: "Lightning \(label)")
            }
            let superCalls = try NemotronSuperToolFixture.calls("Scrolling.</think>" + frame, superBody)
            #expect(superCalls.count == 1 && superCalls[0].function.name == "computer", label)
            if let call = superCalls.first {
                #expect(call.function.arguments["action"] == .string("screenshot"), label)
                Self.assertStringArgument(call, "text", bytesOf: value, label: "Super \(label)")
            }
        }
        let open = "<tool_call>\n<function=computer>\n"
        for refused in ["<parameter=action>\nscroll_down\n", "<parameter=to_coordinate>\n", "<parameter=coordinate>\n\"x\""] {
            #expect(!NemotronToolFixture.allows(refused, lightning, after: open), "Lightning admitted \(refused)")
            #expect(!NemotronToolFixture.allows(refused, superConstraint, after: open), "Super admitted \(refused)")
        }
    }

    @Test func nemotronSuperTruncatedAnswersNeverCompleteInvalidCalls() throws {
        let body = NemotronSuperToolFixture.body(image: false)
        let plan = try NemotronSuperToolFixture.plan(body)
        let full = "Scrolling.</think><tool_call>\n<function=computer>\n<parameter=action>\nscreenshot\n</parameter>\n"
            + "<parameter=coordinate>\n[640, 24]\n</parameter>\n"
            + "<parameter=text>\ncaf\u{E9} \u{65E5}\u{672C}\u{8A9E}\n</parameter>\n"
            + "</function>\n</tool_call>"
        let characters = Array(full)
        let allowedActions: Set<String> = ["key", "type", "left_click", "double_click", "scroll", "screenshot"]
        for offset in [8, 24, 48, 72, 96, characters.count / 2, characters.count - 4, characters.count - 1] {
            let prefix = String(characters[0..<min(offset, characters.count)])
            var output = try NemotronSuperLocalOutput(plan: plan, streaming: false)
            do {
                _ = try output.append(prefix)
                let calls = try output.finish().result.calls
                for call in calls {
                    #expect(call.function.name == "computer", "offset \(offset)")
                    if case .string(let action)? = call.function.arguments["action"] {
                        #expect(allowedActions.contains(action), "offset \(offset): \(action)")
                    }
                }
            } catch let error as NemotronSuperLocalOutput.Failure {
                if case .malformedToolFrame = error {} else {
                    Issue.record("unexpected Super cut failure \(error) at offset \(offset)")
                }
            } catch is MultiModelBatchSchedulerEngineError {
                // A complete prefix whose arguments fail validation is refused; no invalid call completes.
            } catch {
                Issue.record("unexpected Super cut error \(error) at offset \(offset)")
            }
        }
    }

    @Test(arguments: seeds)
    func inklingAutoAndForcedGrammarsHoldSeededUnicodeAndRefuseInvalidArgs(seed: UInt64) throws {
        var rng = FuzzRNG(seed: seed)
        let values = ["plain", "caf\u{E9}", "cafe\u{301}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F600}", "two words", "A-1"]
        let forced = try InklingForcedToolCallTests.constraint()
        let auto = try InklingAutoToolConstraintTests.constraint()
        let end = "<|content_model_end_sampling|>"
        for iteration in 0..<6 {
            let value = rng.pick(values)
            let body = "{\"name\":\"calculate\",\"args\":{\"expression\":\(FuzzJSONWriter.escape(value))}}"
            let call = InklingForcedToolCallTests.call("calculate", body)
            let label = "seed \(seed) iteration \(iteration): \(value.debugDescription)"
            #expect(InklingForcedToolCallTests.walk(call + end, forced) == -1, "forced refused: \(label)")
            #expect(InklingAutoToolConstraintTests.walk(call + end, auto) == -1, "auto refused: \(label)")
            for invalidBody in [
                #"{"name":"calculate","args":{"expression":"x","extra":true}}"#,
                #"{"name":"calculate","args":{"expression":2}}"#,
                #"{"name":"calculate","args":{}}"#,
            ] {
                let invalid = InklingForcedToolCallTests.call("calculate", invalidBody) + end
                #expect(InklingForcedToolCallTests.walk(invalid, forced) == nil, "forced admitted \(invalidBody)")
                #expect(InklingAutoToolConstraintTests.walk(invalid, auto) == nil, "auto admitted \(invalidBody)")
            }
        }
        let undeclared = InklingForcedToolCallTests.call(
            "get_weather", #"{"name":"get_weather","args":{"location":"Boston"}}"#) + end
        #expect(InklingForcedToolCallTests.walk(undeclared, forced) == nil)
        #expect(InklingAutoToolConstraintTests.walk(undeclared, auto) == nil)
    }

    @Test(arguments: seeds)
    func glm53JSONAnswerGrammarAcceptsSeededValuesAndRefusesBrokenAnswers(seed: UInt64) throws {
        var rng = FuzzRNG(seed: seed)
        let profile = JSONAnswerProfile.glm5Next
        let vocabulary = try JSONAnswerVocabulary(
            tokenizer: GLMByteTestTokenizer(), profile: profile, stopTokenIDs: GLMByteTestTokenizer.stops)
        let values = ["plain", "caf\u{E9}", "cafe\u{301}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F600}", "two words", "A-1", "quote\"inside", "back\\slash"]
        for iteration in 0..<5 {
            let value = rng.pick(values)
            var request = try QwenAnswerFixture.request(format: QwenAnswerFixture.schemaFormat(QwenAnswerFixture.schema))
            request.model = "glm-5.3-flash"
            let format = try JSONAnswerFormat(
                try #require(request.responseFormat), forbidding: profile.contentMarkers, family: profile.family)
            let constraint = try JSONAnswerConstraint(
                format: format, profile: profile, vocabulary: vocabulary, initialPhase: .answer, maxTokens: 2_000)
            let answer = "{\"tables_used\":[\(FuzzJSONWriter.escape(value))],\"count\":\(rng.int(0...99)),"
                + "\"label\":\"\(iteration % 2 == 0 ? "a" : "b")\",\"note\":null}"
            var state = constraint.initialState
            for token in GLMByteTestTokenizer.tokens(answer) {
                let allowed = constraint.allowedTokenIDs(state: state, remainingTokens: 2_000)
                #expect(allowed.contains(token), "GLM grammar refused token \(token) of \(answer)")
                state = try #require(constraint.nextState(state: state, tokenID: token), "token \(token) of \(answer)")
            }
            #expect(constraint.nextState(state: state, tokenID: GLMByteTestTokenizer.endOfText) == -1)
            try format.validate(content: answer, finishReason: "stop")
            let missingRequired = #"{"tables_used":["a"]}"#
            #expect(QwenAnswerFixture.walk(missingRequired, constraint) == nil,
                    "GLM grammar admitted an answer missing a required member")
        }
        // A root number cut at the limit stays refused by the format check.
        var integerRequest = try QwenAnswerFixture.request(
            format: QwenAnswerFixture.schemaFormat(#"{"type":"integer"}"#))
        integerRequest.model = "glm-5.3-flash"
        let integerFormat = try JSONAnswerFormat(
            try #require(integerRequest.responseFormat), forbidding: profile.contentMarkers, family: profile.family)
        #expect(throws: (any Error).self) {
            try integerFormat.validate(content: "42", finishReason: "length")
        }
    }

    @Test(arguments: seeds)
    func mimoTemplateAndRawStreamHoldSeededUnicode(seed: UInt64) throws {
        var rng = FuzzRNG(seed: seed)
        let values = ["plain", "caf\u{E9}", "cafe\u{301}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F600}", "two words", "A-1"]
        let context = ChatTemplateFixContext(modelId: "XiaomiMiMo/MiMo-V2.6-Flash-RL", modelType: "mimo_v2")
        let request = try MiMoConsumerFixture.request(choice: #""required""#)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "mimo_v2")
        for iteration in 0..<5 {
            let value = rng.pick(values)
            let arguments = "{\"text\":\(FuzzJSONWriter.escape(value))}"
            let messages: [[String: any Sendable]] = [
                [
                    "role": "assistant", "content": "",
                    "tool_calls": [[
                        "id": "a", "type": "function",
                        "function": ["name": "echo", "arguments": arguments] as [String: any Sendable],
                    ] as [String: any Sendable]] as [any Sendable],
                ],
                ["role": "tool", "tool_call_id": "a", "content": "ok"],
            ]
            let normalized = try ChatTemplateFixes.normalizeMessages(messages, context: context)
            #expect(normalized.count == 2, "MiMo template seed \(seed) iteration \(iteration)")
            let normalizedCalls = normalized[0]["tool_calls"] as? [[String: any Sendable]]
            let normalizedFunction = normalizedCalls?.first?["function"] as? [String: any Sendable]
            if let out = normalizedFunction?["arguments"] as? String {
                #expect(Array(out.utf8) == Array(arguments.utf8),
                        "MiMo normalized history changed Unicode scalar bytes: seed \(seed) iteration \(iteration)")
            } else if let out = normalizedFunction?["arguments"] as? [String: any Sendable],
                      let text = out["text"] as? String {
                #expect(Array(text.utf8) == Array(value.utf8),
                        "MiMo normalized history changed Unicode scalar bytes: seed \(seed) iteration \(iteration)")
            } else {
                Issue.record("MiMo normalized history lost tool-call arguments: seed \(seed) iteration \(iteration)")
            }
            let frame = MiMoConsumerFixture.frame(value)
            for chunking in [1, 3, frame.count] {
                let handler = try #require(try ToolStreamPreparation.makeHandler(
                    request: request, prepared: prepared, modelType: "mimo_v2"))
                let scalars = Array(frame.unicodeScalars)
                for start in stride(from: 0, to: scalars.count, by: chunking) {
                    var chunk = ""
                    chunk.unicodeScalars.append(contentsOf: scalars[start..<min(start + chunking, scalars.count)])
                    _ = handler.processChunk(chunk)
                }
                let calls = handler.finish()
                #expect(calls.count == 1, "MiMo parser count seed \(seed) chunking \(chunking)")
                if let call = calls.first {
                    #expect(call.function.name == "echo")
                    Self.assertStringArgument(call, "text", bytesOf: value,
                        label: "MiMo seed \(seed) chunking \(chunking) \(value.debugDescription)")
                    try ToolConstraintValidation.validate(calls, prepared: prepared)
                }
            }
        }
        let undeclaredFrame = MiMoConsumerFixture.frame("x", name: "other")
        let handler = try #require(try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "mimo_v2"))
        _ = handler.processChunk(undeclaredFrame)
        let undeclaredCalls = handler.finish()
        #expect(undeclaredCalls.map(\.function.name) == ["other"],
                "MiMo parser dropped the undeclared call instead of returning it for refusal")
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate(undeclaredCalls, prepared: prepared)
        }
    }

    @Test(arguments: seeds)
    func sharedSchemaCompileNormalizationAndPolicyAcrossAllTrafficModelTypes(seed: UInt64) throws {
        var generator = FuzzSchemaGenerator(seed: seed)
        let modelTypes = [
            "glm5_next", "mimo_v2", "nemotron_h", "nemotron_h_omni", "inkling2_loop",
            "qwen3_5", "qwen3_5_moe", "prism_hadamard_qwen35", "qwen3_vl_moe",
            "muse_glimmer", "deepseek_v3", "llama",
        ]
        for iteration in 0..<4 {
            let shape = generator.parameters()
            let toolsJSON = Self.strictToolsJSON(shape)
            let bodyString = #"{"model":"fuzz-model","messages":[{"role":"user","content":"hi"}],"max_tokens":256,"tools":"#
                + toolsJSON + "}"
            let normalized = ToolSchemaNormalization.ensureParameterTypes(in: Data(bodyString.utf8))
            let again = ToolSchemaNormalization.ensureParameterTypes(in: normalized)
            let normalizedJSON = try JSONSerialization.jsonObject(with: normalized)
            let againJSON = try JSONSerialization.jsonObject(with: again)
            #expect(ToolSchemaNormalization.sameJSON(normalizedJSON, againJSON),
                    "normalization is not idempotent seed \(seed) iteration \(iteration)")
            let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: normalized)
            #expect(request.tools?.count == 1 && request.tools?.first?.function.name == "fuzz_tool")
            for modelType in modelTypes {
                let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
                #expect(prepared.allowedToolNames.contains("fuzz_tool"),
                        "\(modelType) lost tool declaration seed \(seed) iteration \(iteration)")
            }
            let compiled = try ToolConstraintSchemaCompiler.compile(tools: [FuzzSupport.tool(name: "fuzz_tool", schema: shape)], mode: .required)
            #expect(compiled.count == 1 && compiled[0].name == "fuzz_tool")
            // Response-format compilation on the same schema across the shared subset.
            let responseSchema = try ToolConstraintSchemaCompiler.compileResponseSchema(shape.jsonSchema)
            for valueIndex in 0..<2 {
                let value = generator.value(shape)
                #expect(ToolConstraintValidation.satisfies(value.jsonValue, jsonSchema: shape.jsonSchema),
                        "generator emitted a schema-invalid value seed \(seed) iteration \(iteration) value \(valueIndex)")
                #expect(ToolConstraintValidation.satisfies(value.jsonValue, schema: responseSchema),
                        "compiled response schema disagrees with the broad validator seed \(seed) iteration \(iteration)")
                #expect(ToolConstraintValidation.satisfies(value.jsonValue, jsonSchema: shape.jsonSchema))
            }
            if let invalid = generator.invalidValue(shape) {
                #expect(!ToolConstraintValidation.satisfies(invalid.jsonValue, jsonSchema: shape.jsonSchema),
                        "generator emitted an invalid value the broad validator accepts seed \(seed) iteration \(iteration)")
                #expect(!ToolConstraintValidation.satisfies(invalid.jsonValue, schema: responseSchema),
                        "compiled response schema admitted a schema-invalid value seed \(seed) iteration \(iteration)")
            }
        }
    }
}
