// Copyright © 2026 Eigen Labs.
//
// Proven tests for the default-off O5-FUZZ strictness fixes:
// DARKBLOOM_GRAMMAR_STRICT_UNICODE (call-name and compiled-schema scalar
// identity; Flint JSON strings/keys only well-formed UTF-8) and
// DARKBLOOM_TOOL_SCHEMA_REF_UNION_TYPES (union branch type inference).
// The switch-off cases pin the parent behavior byte for byte.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

@Suite("Fuzz strictness flags: exact Unicode call names, compiled schema keys and enums, UTF-8, ref union types")
struct ToolCallFuzzStrictUnicodeTests {
    private typealias V = MLXLMCommon.JSONValue

    private static let strictTools = #"""
    [{"type":"function","function":{"name":"Key","strict":true,"parameters":{"type":"object",
      "properties":{"x":{"type":"string"},"Key":{"type":"string"}},"required":["x"],
      "additionalProperties":false}}}]
    """#

    private static let namedBody = StrictToolFixture.body(
        tools: strictTools, choice: #"{"type":"function","function":{"name":"Key"}}"#)

    private static func kelvinCall(arguments: [String: V] = ["x": .string("ok")]) -> ToolCall {
        ToolCall(function: .init(name: "\u{212A}ey", arguments: arguments))
    }

    @Test func theFlagsAreDefaultOffAndForwardedToTheLaunchAgent() {
        #expect(ToolConstraintValidation.strictUnicodeEnvironmentKey == "DARKBLOOM_GRAMMAR_STRICT_UNICODE")
        #expect(ToolSchemaRefResolution.refUnionTypesEnvironmentKey == "DARKBLOOM_TOOL_SCHEMA_REF_UNION_TYPES")
        #expect(ToolConstraintValidation.unionSiblingTypeEnvironmentKey == "DARKBLOOM_TOOL_SCHEMA_UNION_SIBLING_TYPE")
        for word in [nil, "", "0", "off", "false", "no", "maybe"] as [String?] {
            #expect(!InklingAutoCallRetry.isEnabled(word), "\(word ?? "unset")")
        }
        for word in ["1", "on", "true", "yes", " ON "] {
            #expect(InklingAutoCallRetry.isEnabled(word), word)
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolConstraintValidation.strictUnicodeEnvironmentKey))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolSchemaRefResolution.refUnionTypesEnvironmentKey))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolConstraintValidation.unionSiblingTypeEnvironmentKey))
        #expect(!ToolConstraintValidation.exactUnicode)
        #expect(!ToolConstraintValidation.enforcesUnionSiblingType)
        #expect(!ToolSchemaRefResolution.refUnionTypes)
        let keys = [
            ToolConstraintValidation.strictUnicodeEnvironmentKey,
            ToolConstraintValidation.unionSiblingTypeEnvironmentKey,
            ToolSchemaRefResolution.refUnionTypesEnvironmentKey,
        ]
        for key in keys {
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "1"], injected: [], qwen4ResidencyProjected: false)[key] == "1")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: " ON "], injected: [], qwen4ResidencyProjected: false)[key] == " ON ")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"], injected: [], qwen4ResidencyProjected: false)[key] == "0")
            #expect(LaunchAgent.passthroughEnvironment(from: [key: ""], injected: [], qwen4ResidencyProjected: false)[key] == nil)
            let plist = LaunchAgent.makeServicePlist(
                label: "test", programArguments: ["/bin/true"], logPath: "/tmp/test.log", environment: [key: "1"])
            #expect((plist["EnvironmentVariables"] as? [String: String])?[key] == "1")
        }
    }

    @Test func streamingNameGateRejectsCanonicalEquivalentAliasOnlyWhenOn() {
        let allowed: Set<String> = ["Key"]
        #expect(ToolConstraintValidation.$exactUnicode.withValue(false) {
            ToolConstraintValidation.allowsDeclaredName("\u{212A}ey", in: allowed)
        })
        #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.allowsDeclaredName("\u{212A}ey", in: allowed)
        })
        #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.allowsDeclaredName("Key", in: allowed)
        })
    }

    @Test func canonicalEquivalentNamedCallIsAcceptedOffAndRefusedOn() throws {
        let (_, prepared) = try StrictToolFixture.prepared(Self.namedBody, modelType: "qwen3_5")
        let call = Self.kelvinCall()
        try ToolConstraintValidation.$exactUnicode.withValue(false) {
            try ToolConstraintValidation.validate([call], prepared: prepared)
            #expect(!ToolConstraintValidation.breaksDeclaration(call, prepared: prepared))
        }
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.$exactUnicode.withValue(true) {
                try ToolConstraintValidation.validate([call], prepared: prepared)
            }
        }
        #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.breaksDeclaration(call, prepared: prepared)
        })
        // The exact declared ASCII name still validates with the switch on.
        let exact = ToolCall(function: .init(name: "Key", arguments: ["x": .string("ok")]))
        try ToolConstraintValidation.$exactUnicode.withValue(true) {
            try ToolConstraintValidation.validate([exact], prepared: prepared)
            #expect(!ToolConstraintValidation.breaksDeclaration(exact, prepared: prepared))
        }
        // tool_choice naming the declared function by canonical alias is accepted by the parent
        // and refused when the strict switch is on.
        let aliasName = "\u{212A}ey"
        let aliasBody = StrictToolFixture.body(
            tools: Self.strictTools, choice: "{\"type\":\"function\",\"function\":{\"name\":\"\(aliasName)\"}}")
        try ToolConstraintValidation.$exactUnicode.withValue(false) {
            _ = try StrictToolFixture.prepared(aliasBody, modelType: "qwen3_5")
        }
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.$exactUnicode.withValue(true) {
                _ = try StrictToolFixture.prepared(aliasBody, modelType: "qwen3_5")
            }
        }
    }

    @Test func compiledSubsetSchemaUsesScalarIdentityWhenOnAndCanonicalLookupWhenOff() throws {
        let schema = try ToolConstraintSchemaCompiler.compileResponseSchema(.object([
            "type": .string("object"),
            "properties": .object([
                "Key": .object([
                    "type": .string("string"),
                    "enum": .array([.string("caf\u{E9}")]),
                ]),
                "Other": .object(["type": .string("string")]),
            ]),
            "required": .array([.string("Key")]),
            "additionalProperties": .bool(false),
        ]))
        let kelvinKey = V.object(["\u{212A}ey": .string("caf\u{E9}")])
        let decomposedEnum = V.object(["Key": .string("cafe\u{301}")])
        #expect(ToolConstraintValidation.satisfies(kelvinKey, schema: schema), "parent canonical key lookup")
        #expect(ToolConstraintValidation.satisfies(decomposedEnum, schema: schema), "parent canonical enum lookup")
        #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.satisfies(kelvinKey, schema: schema)
        }, "Kelvin-sign key is not the declared ASCII Key")
        #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.satisfies(decomposedEnum, schema: schema)
        }, "decomposed enum is not the declared precomposed scalar sequence")
        let exact = V.object(["Key": .string("caf\u{E9}")])
        #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
            ToolConstraintValidation.satisfies(exact, schema: schema)
        })
        // The broad validator is already scalar-identity exact in both modes.
        #expect(!ToolConstraintValidation.satisfies(kelvinKey, jsonSchema: .object([
            "type": .string("object"),
            "properties": .object(["Key": .object(["type": .string("string")])]),
            "required": .array([.string("Key")]),
            "additionalProperties": .bool(false),
        ])))
        // A canonically equivalent required name cannot link to the declared ASCII property when on.
        let aliasRequired = OpenAITool(function: .init(name: "Key", parameters: .object([
            "type": .string("object"),
            "properties": .object(["Key": .object(["type": .string("string")])]),
            "required": .array([.string("\u{212A}ey")]),
            "additionalProperties": .bool(false),
        ])))
        let offCompiled = try ToolConstraintValidation.$exactUnicode.withValue(false) {
            try ToolConstraintSchemaCompiler.compile(tools: [aliasRequired], mode: .required)
        }
        #expect(offCompiled.count == 1)
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.$exactUnicode.withValue(true) {
                _ = try ToolConstraintSchemaCompiler.compile(tools: [aliasRequired], mode: .required)
            }
        }
    }

    private static func flintGrammar() throws -> FlintJSONGrammar {
        try FlintJSONGrammar(schema: nil, forbidding: [], family: "test")
    }

    private static func flintAdmitsBytes(_ grammar: FlintJSONGrammar, _ bytes: [UInt8]) -> Bool {
        var state = FlintJSONState(grammar: grammar)
        for byte in bytes {
            guard state.consume(byte, grammar: grammar) else { return false }
        }
        return state.isComplete(grammar)
    }

    private static func stringPayload(_ inner: [UInt8]) -> [UInt8] {
        Array("{\"s\":\"".utf8) + inner + Array("\"}".utf8)
    }

    private static func keyPayload(_ inner: [UInt8]) -> [UInt8] {
        Array("{\"".utf8) + inner + Array("\":1}".utf8)
    }

    @Test func flintStringLexerRefusesInvalidUTF8OnlyWhenTheSwitchIsOn() throws {
        let grammar = try Self.flintGrammar()
        let invalid: [(String, [UInt8])] = [
            ("stray continuation", [0x80]),
            ("truncated two-byte", [0xC3]),
            ("truncated three-byte", [0xE2, 0x82]),
            ("overlong two-byte", [0xC0, 0xAF]),
            ("surrogate encoding", [0xED, 0xA0, 0x80]),
            ("above U+10FFFF", [0xF4, 0x90, 0x80, 0x80]),
            ("bad first continuation E0", [0xE0, 0x80, 0x80]),
            ("bad first continuation F0", [0xF0, 0x80, 0x80, 0x80]),
            ("wrong byte mid-sequence E2", [0xE2, 0x41, 0x41]),
            ("quote mid-sequence C3", [0xC3, 0x22]),
            ("invalid lead F5", [0xF5, 0x80, 0x80, 0x80]),
            ("invalid lead FF", [0xFF]),
        ]
        for (label, bytes) in invalid {
            let payload = Self.stringPayload(bytes)
            #expect(ToolConstraintValidation.$exactUnicode.withValue(false) {
                Self.flintAdmitsBytes(grammar, payload)
            }, "parent permissive lexer admits \(label)")
            #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
                Self.flintAdmitsBytes(grammar, payload)
            }, "strict lexer must refuse \(label)")
            let key = Self.keyPayload(bytes)
            #expect(ToolConstraintValidation.$exactUnicode.withValue(false) {
                Self.flintAdmitsBytes(grammar, key)
            }, "parent permissive key lexer admits \(label)")
            #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
                Self.flintAdmitsBytes(grammar, key)
            }, "strict key lexer must refuse \(label)")
            #expect((try? JSONDecoder().decode([String: String].self, from: Data(payload))) == nil,
                    "JSONDecoder refuses \(label)")
        }
        // Well-formed scalars across every UTF-8 length still pass when on.
        for scalar in ["A", "\u{7F}", "caf\u{E9}", "\u{65E5}\u{672C}\u{8A9E}", "\u{1F600}", "\u{10FFFF}"] {
            let payload = Self.stringPayload(Array(scalar.utf8))
            #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
                Self.flintAdmitsBytes(grammar, payload)
            }, "strict lexer refuses valid \(scalar.debugDescription)")
            #expect((try? JSONDecoder().decode([String: String].self, from: Data(payload))) != nil)
            let key = Self.keyPayload(Array(scalar.utf8))
            #expect(ToolConstraintValidation.$exactUnicode.withValue(true) {
                Self.flintAdmitsBytes(grammar, key)
            }, "strict lexer refuses valid key \(scalar.debugDescription)")
        }
        // A sequence cut before its closing quote is never complete when on.
        let truncated = Array("{\"s\":\"".utf8) + [0xE2, 0x82]
        #expect(!ToolConstraintValidation.$exactUnicode.withValue(true) {
            var state = FlintJSONState(grammar: grammar)
            for byte in truncated {
                guard state.consume(byte, grammar: grammar) else { return false }
            }
            return state.isComplete(grammar)
        })
    }

    @Test func unionSiblingTypeIsEnforcedOnlyWhenTheSwitchIsOn() {
        let stringAnyOf: V = .object([
            "type": .string("string"),
            "anyOf": .array([.object(["minLength": .int(1)])]),
        ])
        let objectAnyOf: V = .object([
            "type": .string("object"),
            "anyOf": .array([.object(["required": .array([.string("a")])])]),
        ])
        let stringOneOf: V = .object([
            "type": .string("string"),
            "oneOf": .array([.object(["minLength": .int(1)])]),
        ])
        let n16: V = .object([
            "type": .string("string"),
            "anyOf": .array([
                .object(["minLength": .int(1)]),
                .object(["type": .string("integer")]),
            ]),
        ])
        for (schema, value) in [
            (stringAnyOf, V.int(5)), (objectAnyOf, V.string("x")), (stringOneOf, V.int(5)), (n16, V.int(5)),
        ] {
            #expect(ToolConstraintValidation.$enforcesUnionSiblingType.withValue(false) {
                ToolConstraintValidation.satisfies(value, jsonSchema: schema)
            }, "parent path keeps accepting the invalid value")
            #expect(!ToolConstraintValidation.$enforcesUnionSiblingType.withValue(true) {
                ToolConstraintValidation.satisfies(value, jsonSchema: schema)
            }, "flag enforces conjunctive sibling type")
            #expect(ToolConstraintValidation.$enforcesUnionSiblingType.withValue(true) {
                ToolConstraintValidation.jsonSchemaVerdict(value, jsonSchema: schema) == .fail
            })
        }
        // A render-repaired union (sibling type matches a branch) keeps the repair exemption.
        let hint: V = .object([
            "type": .string("string"),
            "anyOf": .array([
                .object(["type": .string("string")]),
                .object(["type": .string("integer")]),
            ]),
        ])
        #expect(ToolConstraintValidation.$enforcesUnionSiblingType.withValue(true) {
            ToolConstraintValidation.satisfies(.int(5), jsonSchema: hint)
        })
    }

    @Test func handlerAndRecoveryNameGatesRejectCanonicalAliasOnlyWhenOn() throws {
        let alias = "\u{212A}ey"
        let body = StrictToolFixture.body(tools: Self.strictTools, parallel: true, maxTokens: 512)
        var request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(body.utf8))
        request.stream = true
        request.streamToolCallDeltas = true
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "qwen3_5")
        func partialCallStarts(flag: Bool) throws -> [String] {
            try ToolConstraintValidation.$exactUnicode.withValue(flag) {
                let handler = try #require(try ToolStreamPreparation.makeHandler(
                    request: request, prepared: prepared, modelType: "qwen3_5", streamToolCalls: true))
                #expect(handler.streamsCalls)
                let partial = "<tool_call>\n<function=\(alias)>\n<parameter=x>\nok\n"
                return handler.processChunkSegments(partial).compactMap { segment in
                    if case .callStarted(let name) = segment { return name }
                    return nil
                }
            }
        }
        #expect(try partialCallStarts(flag: false).contains(alias))
        #expect(try partialCallStarts(flag: true).isEmpty)

        func qwen4RejectsAlias(flag: Bool) -> Bool {
            var rejected = false
            ToolConstraintValidation.$exactUnicode.withValue(flag) {
                let pieces = ["<eos>", "<tool_call>", "<function=Key><parameter=x>", "ok",
                              "</parameter></function></tool_call>", "<think>", "<think></think>", "x>y"]
                do {
                    _ = try Qwen4NativeToolConstraint(
                        mode: .named(alias), maxTokens: 32,
                        vocabulary: Qwen4ToolFramingVocabulary(pieces: pieces.map(Optional.some), stopTokenIDs: [0]),
                        nativePrefix: "<think>", allowsParallel: false, allowedToolNames: ["Key"], masksEnabled: false)
                } catch is ToolConstraintSchemaError {
                    rejected = true
                } catch {
                    Issue.record("unexpected Qwen4 framing error: \(error)")
                }
            }
            return rejected
        }
        #expect(!qwen4RejectsAlias(flag: false))
        #expect(qwen4RejectsAlias(flag: true))

        let gptBody = "{\"model\":\"gpt-oss-20b\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"tools\":"
            + Self.strictTools + "}"
        let gptRequest = try ProviderLoop.decodeOpenAIRequest(Data(gptBody.utf8))
        let gptPrepared = try ToolChoicePromptPolicy.prepare(gptRequest, modelType: "gpt_oss")
        let recoveryText = "<|channel|>analysis<|message|>I should call it. assistant<|channel|>commentary "
            + "to=functions.\(alias)<|channel|>commentary json<|message|>{\"x\":\"ok\"}"
        let recoveredOff = ToolConstraintValidation.$exactUnicode.withValue(false) {
            GPTOSSToolCallRecovery.analysisCall(recoveryText, prepared: gptPrepared)
        }
        #expect(recoveredOff?.function.name == alias)
        let recoveredOn = ToolConstraintValidation.$exactUnicode.withValue(true) {
            GPTOSSToolCallRecovery.analysisCall(recoveryText, prepared: gptPrepared)
        }
        #expect(recoveredOn == nil)

        func harmonyProcessThrows(flag: Bool) throws -> Bool {
            try ToolConstraintValidation.$exactUnicode.withValue(flag) {
                let handler = try #require(try ToolStreamPreparation.makeHandler(
                    request: gptRequest, prepared: gptPrepared, modelType: "gpt_oss", streamToolCalls: false))
                var router = NativeToolStreamRouter(handler: handler, requiresToolCall: false, nativePrefix: nil,
                    streamedCalls: gptPrepared, harmonyAutoToolGrammar: true)
                do {
                    _ = try router.process("assistant<|channel|>commentary to=functions.\(alias)<|channel|>commentary json<|message|>{\"x\":\"ok\"}")
                    return false
                } catch {
                    return true
                }
            }
        }
        #expect(try !harmonyProcessThrows(flag: false))
        #expect(try harmonyProcessThrows(flag: true))

        func harmonyCallThrows(flag: Bool) throws -> Bool {
            try ToolConstraintValidation.$exactUnicode.withValue(flag) {
                let handler = try #require(try ToolStreamPreparation.makeHandler(
                    request: gptRequest, prepared: gptPrepared, modelType: "gpt_oss", streamToolCalls: false))
                let router = NativeToolStreamRouter(handler: handler, requiresToolCall: false, nativePrefix: nil,
                    streamedCalls: gptPrepared, harmonyAutoToolGrammar: true)
                do {
                    try router.refuseUndeclaredHarmonyCall(
                        ToolCall(function: .init(name: alias, arguments: ["x": .string("ok")])))
                    return false
                } catch {
                    return true
                }
            }
        }
        #expect(try !harmonyCallThrows(flag: false))
        #expect(try harmonyCallThrows(flag: true))
    }

    @Test func ownerStreamingNameGatesRejectCanonicalAliasOnlyWhenOn() throws {
        let alias = "\u{212A}ey"
        let glmBody = "{\"model\":\"glm-5.3-flash\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],"
            + "\"stream\":true,\"tools\":" + Self.strictTools + "}"
        let glmRequest = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(glmBody.utf8))
        let glmPrepared = try ToolChoicePromptPolicy.prepare(glmRequest, modelType: "glm5_next")
        func glmExposedNames(flag: Bool) throws -> [String] {
            try ToolConstraintValidation.$exactUnicode.withValue(flag) {
                let handler = try #require(try ToolStreamPreparation.makeHandler(
                    request: glmRequest, prepared: glmPrepared, modelType: "glm5_next", streamToolCalls: false))
                var router = NativeToolStreamRouter(handler: handler, requiresToolCall: false, nativePrefix: nil,
                    tools: glmPrepared.tools?.map { $0.toolSpec() }, streamedCalls: glmPrepared, streamsGLMCalls: true)
                let frame = "<tool_call>\(alias)<arg_key>x</arg_key><arg_value>ok</arg_value></tool_call>"
                var names: [String] = []
                do {
                    for event in try router.process(frame) {
                        if case .toolCallDelta(let delta) = event, let name = delta.name { names.append(name) }
                    }
                } catch is MultiModelBatchSchedulerEngineError {
                    // An expected strict refusal leaves no call delta to expose.
                }
                return names
            }
        }
        #expect(try glmExposedNames(flag: false).contains(alias))
        #expect(try !glmExposedNames(flag: true).contains(alias))

        let superBody = Data(("{\"model\":\"" + NemotronSuperLocalBinding.modelID
            + "\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":true,\"tools\":"
            + Self.strictTools + "}").utf8)
        var formatted = try OpenAIResponseFormatSupport.preparedRequest(ProviderLoop.decodeOpenAIRequest(superBody))
        formatted.stream = true
        formatted.streamToolCallDeltas = true
        let plan = try NemotronSuperRequestPlan(body: superBody, formatted: formatted)
        func superExposedNames(flag: Bool) throws -> [String] {
            try ToolConstraintValidation.$exactUnicode.withValue(flag) {
                var output = try NemotronSuperLocalOutput(plan: plan, streaming: true)
                let content = String(repeating: "abcdef", count: 80)
                let prefix = "Thinking.</think><tool_call>\n<function=\(alias)>\n<parameter=x>\n\(content)"
                var events: [MLXServerGenerationEvent] = []
                do {
                    events = try output.append(prefix)
                } catch let error as NemotronSuperLocalOutput.Failure {
                    if case .malformedToolFrame = error {} else { throw error }
                } catch is MultiModelBatchSchedulerEngineError {
                    // An expected strict refusal leaves no call delta to expose.
                }
                return events.compactMap { event in
                    if case .toolCallDelta(let delta) = event { return delta.name }
                    return nil
                }
            }
        }
        #expect(try superExposedNames(flag: false).contains(alias))
        #expect(try !superExposedNames(flag: true).contains(alias))
    }

    @Test func refUnionTargetTypeInfersStringOnlyWhenTheSwitchIsOn() throws {
        let body = #"""
        {"model":"mimo","messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"V","parameters":{"type":"object","properties":{"v":{"$ref":"#/$defs/V"},"n":{"$ref":"#/$defs/N"},"e":{"$ref":"#/$defs/E"},"o":{"$ref":"#/$defs/O"},"a":{"$ref":"#/$defs/A"},"z":{"$ref":"#/$defs/Z"},"m":{"$ref":"#/$defs/M"}},"$defs":{"V":{"anyOf":[{"const":"a"},{"const":"b"}]},"N":{"anyOf":[{"type":["string","null"]},{"type":"null"}]},"E":{"oneOf":[{"enum":["x","y"]},{"type":"null"}]},"O":{"anyOf":[{"properties":{"x":{"type":"string"}}},{"type":"null"}]},"A":{"anyOf":[{"items":{"type":"string"}},{"type":"null"}]},"Z":{"anyOf":[{"type":"null"}]},"M":{"anyOf":[{"const":"a"},{"const":1}]}}}}}]}
        """#
        func propertyTypes() throws -> [String: String] {
            let out = ToolSchemaRefResolution.resolveBody(Data(body.utf8), mode: .typed)
            let root = try #require(try JSONSerialization.jsonObject(with: out) as? [String: Any])
            let tools = try #require(root["tools"] as? [[String: Any]])
            let function = try #require(tools.first?["function"] as? [String: Any])
            let parameters = try #require(function["parameters"] as? [String: Any])
            let properties = try #require(parameters["properties"] as? [String: Any])
            var types: [String: String] = [:]
            for key in ["v", "n", "e", "o", "a", "z", "m"] {
                let property = try #require(properties[key] as? [String: Any])
                types[key] = (property["type"] as? String) ?? "missing"
            }
            return types
        }
        let off = try ToolSchemaRefResolution.$refUnionTypes.withValue(false) { try propertyTypes() }
        for key in ["v", "n", "e", "o", "a", "z", "m"] {
            #expect(off[key] == "object", "parent union inference falls back to object for \(key)")
        }
        let on = try ToolSchemaRefResolution.$refUnionTypes.withValue(true) { try propertyTypes() }
        #expect(on["v"] == "string", "const union target inference")
        #expect(on["n"] == "string", "array type union target inference")
        #expect(on["e"] == "string", "enum union target inference")
        #expect(on["o"] == "object", "object-keyword union target inference")
        #expect(on["a"] == "array", "array-keyword union target inference")
        #expect(on["z"] == "object", "all-null union keeps the object fallback")
        #expect(on["m"] == "object", "mixed-kind union keeps the object fallback")
    }
}
