// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A parameter that admits only null (`{"enum": [null]}`, `{"const": null}`,
/// or a local `$ref` to one) and a Qwen XML call that passes `null` for it.
/// `OpenAITool.toolSpec()` writes the schema's JSON null as a value the SDK's
/// argument reader takes for a string, so the call keeps the text "null" and
/// breaks the caller's schema; with `ToolArgumentNulls` the parser's
/// declarations write null as `NSNull` and the argument is JSON null
/// (`ToolArgumentSchemas.parserSpecs`). The production decode, preparation,
/// parser and validator over a scripted model frame, with the switch passed in.
@Suite("Tool arguments: a null-only parameter reads as null")
struct ToolArgumentNullsTests {
    private static let modelID = "qwen3.6-35b-a3b"
    private static let modelType = "qwen3_5_moe"

    /// Client parameter objects whose `p` admits only null.
    private static var shapes: [(label: String, parameters: [String: Any])] {
        [
            ("enum", ["type": "object", "properties": ["p": ["enum": [NSNull()]]], "required": ["p"]]),
            ("enum with a description", ["type": "object", "required": ["p"],
                "properties": ["p": ["description": "Must be null.", "enum": [NSNull()]]]]),
            ("const", ["type": "object", "properties": ["p": ["const": NSNull()]], "required": ["p"]]),
            ("local reference", ["type": "object", "required": ["p"],
                "properties": ["p": ["$ref": "#/$defs/Nothing"]],
                "$defs": ["Nothing": ["description": "Must be null.", "enum": [NSNull()]]]]),
        ]
    }

    private static func body(_ parameters: [String: Any], strict: Bool, model: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "model": model ?? modelID,
            "messages": [["role": "user", "content": "Clear it."]],
            "tools": [["type": "function", "function": [
                "name": "clear", "strict": strict, "parameters": parameters,
            ] as [String: Any]]],
            "tool_choice": "auto",
        ] as [String: Any])
    }

    /// The arguments of the one call in a Qwen XML frame passing `null`, and
    /// whether they pass the caller's schema.
    private static func serve(_ parameters: [String: Any], strict: Bool, nulls: Bool, names: [String] = ["p"],
                              frame: String? = nil) throws
        -> (arguments: [String: MLXLMCommon.JSONValue], valid: Bool)
    {
        let data = try body(parameters, strict: strict)
        let request = try ProviderLoop.decodeOpenAIRequest(data, modelType: modelType)
        // The caller's declarations as sent, as the serving path keeps them.
        let declared = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: data).tools
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
            .withDeclaredTools(declared, modelType: modelType)
        let format = try ServerToolParser.resolve(requested: request.toolCallParser, modelType: modelType)
        let handler = BatchedToolStreamHandler(format: format,
            tools: ToolArgumentSchemas.parserSpecs(prepared.argumentTools ?? prepared.tools, nulls: nulls),
            streaming: nil)
        let passed = names.map { "<parameter=\($0)>\nnull\n</parameter>\n" }.joined()
        _ = handler.processChunk(frame ?? "<tool_call>\n<function=clear>\n" + passed + "</function>\n</tool_call>")
        let calls = handler.finish()
        let arguments = try #require(calls.first?.function.arguments)
        let valid = (try? ToolConstraintValidation.validate(calls, prepared: prepared)) != nil
            && !ToolConstraintValidation.breaksDeclaration(calls[0], prepared: prepared)
        return (arguments, valid)
    }

    @Test func theSwitchIsOnForTheDefaultQwenModelsUnlessSetAndIsForwarded() {
        #expect(ToolArgumentNulls.environmentKey == "DARKBLOOM_TOOL_ARGUMENT_NULLS")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolArgumentNulls.environmentKey))
        #expect(ToolArgumentNulls.configured
            == ToolArgumentNulls.setting(ProcessInfo.processInfo.environment[ToolArgumentNulls.environmentKey]))
        #expect(ToolArgumentNulls.enabled == (ToolArgumentNulls.configured ?? false))
        // Qwen 3.5 9B registers as 'Qwen3.5-9B'; the list holds it lowercase.
        let defaultOn: [String?] = [Self.modelID, "qwen3.6-35b-a3b-vl-mtp-mxfp8", "Qwen3.6-35B-A3B",
                                    "qwen3.5-35b-a3b", "Qwen3.5-35B-A3B", "Qwen3.5-9B", "qwen3.5-9b"]
        // Unchanged: Qwen 3.8, gpt-oss and MiMo stay off, and only the exact 9B id counts.
        let others: [String?] = ["EigenLabs/Qwen3.8-27B-4bit", "EigenLabs/Qwen3.8-27B-4bit-mtp", "gpt-oss-20b",
                                 "mimo-v2.6-flash-mopd", "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp", "glm-5", "gpt-oss-120b",
                                 "gemma-4-26b-qat-4bit", nil]
        for model in defaultOn { #expect(ToolArgumentNulls.isOn(forModel: model, configured: nil)) }
        for model in others { #expect(!ToolArgumentNulls.isOn(forModel: model, configured: nil)) }
        for model in defaultOn + others {
            #expect(ToolArgumentNulls.isOn(forModel: model, configured: true))
            #expect(!ToolArgumentNulls.isOn(forModel: model, configured: false))
        }
        #expect(ToolArgumentNulls.setting(nil) == nil)
        #expect(ToolArgumentNulls.setting(" ") == nil)
        for raw in ["1", " ON ", "true", "Yes"] { #expect(ToolArgumentNulls.setting(raw) == true) }
        for raw in ["0", "off", "false", "no", "maybe"] { #expect(ToolArgumentNulls.setting(raw) == false) }
    }

    /// The serving path's handler (`ToolStreamPreparation.makeHandler`) with
    /// the switch unset: a Qwen 3.6 call reads the null as null.
    @Test func unsetTheServingHandlerReadsNullOnQwen36() throws {
        guard ToolArgumentNulls.configured == nil else { return }
        let data = try Self.body(Self.shapes[0].parameters, strict: false)
        let request = try ProviderLoop.decodeOpenAIRequest(data, modelType: Self.modelType)
        let declared = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: data).tools
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: Self.modelType)
            .withDeclaredTools(declared, modelType: Self.modelType)
        let handler = try #require(try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: Self.modelType, streamToolCalls: false))
        _ = handler.processChunk("<tool_call>\n<function=clear>\n<parameter=p>\nnull\n</parameter>\n</function>\n</tool_call>")
        #expect(handler.finish().first?.function.arguments["p"] == .null)
    }

    /// The same serving path for Qwen 3.5 9B, as it registers ('Qwen3.5-9B',
    /// `model_type` `qwen3_5`): with the switch unset, its call reads the null
    /// as null too.
    @Test func unsetTheServingHandlerReadsNullOnQwen35NineB() throws {
        guard ToolArgumentNulls.configured == nil else { return }
        let modelType = "qwen3_5"
        let data = try Self.body(Self.shapes[0].parameters, strict: false, model: "Qwen3.5-9B")
        let request = try ProviderLoop.decodeOpenAIRequest(data, modelType: modelType)
        let declared = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: data).tools
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: modelType)
            .withDeclaredTools(declared, modelType: modelType)
        let handler = try #require(try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: modelType, streamToolCalls: false))
        _ = handler.processChunk("<tool_call>\n<function=clear>\n<parameter=p>\nnull\n</parameter>\n</function>\n</tool_call>")
        #expect(handler.finish().first?.function.arguments["p"] == .null)
    }

    @Test(arguments: shapes.map(\.label))
    func withTheSwitchNullReadsAsNullAndPasses(_ label: String) throws {
        let shape = try #require(Self.shapes.first { $0.label == label })
        for strict in [false, true] {
            let served = try Self.serve(shape.parameters, strict: strict, nulls: true)
            #expect(served.arguments["p"] == .null, "\(label), strict \(strict)")
            #expect(served.valid, "\(label), strict \(strict)")
        }
    }

    /// Off, the reader keeps the text, as before: the case this switch fixes.
    /// (`const: null` is typed `null` without a null value in `enum`, so it
    /// reads as null either way.)
    @Test(arguments: shapes.map(\.label).filter { $0 != "const" })
    func withoutTheSwitchNullStaysText(_ label: String) throws {
        let shape = try #require(Self.shapes.first { $0.label == label })
        let served = try Self.serve(shape.parameters, strict: false, nulls: false)
        #expect(served.arguments["p"] == .string("null"), "\(label)")
    }

    /// An OpenAI `strict` nullable enum (`type: [string, null]` with `null` among
    /// its values): null reads as null with the switch, and stays the text
    /// "null" without it.
    @Test func aNullableEnumReadsNullWithTheSwitch() throws {
        let parameters: [String: Any] = ["type": "object", "required": ["p"],
            "properties": ["p": ["type": ["string", "null"], "enum": ["a", "b", NSNull()]]]]
        for strict in [false, true] {
            let on = try Self.serve(parameters, strict: strict, nulls: true)
            #expect(on.arguments["p"] == .null, "strict \(strict)")
            #expect(on.valid, "strict \(strict)")
        }
        #expect(try Self.serve(parameters, strict: false, nulls: false).arguments["p"] == .string("null"))
    }

    /// Every other value is written as `toolSpec()` writes it.
    @Test func onlyNullChangesInTheParserDeclarations() throws {
        let tool = try JSONDecoder().decode(OpenAITool.self, from: Data(#"""
            {"type":"function","function":{"name":"f","strict":true,"parameters":{"type":"object",
            "properties":{"a":{"type":"integer","minimum":1,"enum":[1,2.5,null]},"b":{"type":"string","default":"x"},
            "c":{"type":"boolean"}},"required":["a"]}}}
            """#.utf8))
        let off = try #require(ToolArgumentSchemas.parserSpecs([tool], nulls: false)?.first)
        // Off is exactly today's declaration.
        #expect(MLXLMCommon.JSONValue.from(off) == MLXLMCommon.JSONValue.from(tool.toolSpec()))
        let on = try #require(ToolArgumentSchemas.parserSpecs([tool], nulls: true)?.first)
        let function = try #require(on["function"] as? [String: any Sendable])
        let parameters = try #require(function["parameters"] as? [String: any Sendable])
        #expect(MLXLMCommon.JSONValue.from(parameters) == tool.function.parameters)
        let a = try #require((parameters["properties"] as? [String: any Sendable])?["a"] as? [String: any Sendable])
        #expect((a["enum"] as? [any Sendable])?.last is NSNull)
        // The rest of the spec is toolSpec()'s.
        let offFunction = try #require(off["function"] as? [String: any Sendable])
        #expect(function["name"] as? String == offFunction["name"] as? String)
        #expect(function["strict"] as? Bool == offFunction["strict"] as? Bool)
        #expect(on["type"] as? String == off["type"] as? String)
        #expect(ToolArgumentSchemas.parserSpecs(nil, nulls: true) == nil)
    }

    /// Parameters whose `p` admits both the string "null" and JSON null, the
    /// null only through a value (`enum`, `const`): a Qwen XML call writes
    /// both as `null`, and the call keeps the string, with the switch or not.
    private static var nullStringShapes: [(label: String, parameters: [String: Any])] {
        [
            ("enum", ["type": "object", "required": ["p"], "properties": ["p": ["enum": ["a", "null", NSNull()]]]]),
            ("typed enum", ["type": "object", "required": ["p"],
                "properties": ["p": ["type": ["string", "null"], "enum": ["a", "null", NSNull()]]]]),
            ("union of consts", ["type": "object", "required": ["p"],
                "properties": ["p": ["anyOf": [["const": "null"], ["enum": [NSNull()]]]]]]),
            ("local reference", ["type": "object", "required": ["p"],
                "properties": ["p": ["$ref": "#/$defs/Choice"]],
                "$defs": ["Choice": ["enum": ["a", "null", NSNull()]]]]),
            // A reviewer's synthetic opposite-intent fixture (mixed-enum.json), its `v` as `p`.
            ("null first, closed", ["type": "object", "required": ["p"], "additionalProperties": false,
                "properties": ["p": ["enum": [NSNull(), "null"]]]]),
        ]
    }

    /// A typed JSON frame says which it is: null stays null and the string
    /// "null" stays the string, with the switch on or off.
    @Test func aTypedJSONFrameKeepsEitherIntent() throws {
        let parameters: [String: Any] = ["type": "object", "required": ["p"], "additionalProperties": false,
            "properties": ["p": ["enum": [NSNull(), "null"]]]]
        let frames: [(String, MLXLMCommon.JSONValue)] = [
            (#"<tool_call>{"name":"clear","arguments":{"p":null}}</tool_call>"#, .null),
            (#"<tool_call>{"name":"clear","arguments":{"p":"null"}}</tool_call>"#, .string("null")),
        ]
        for nulls in [false, true] {
            for (frame, expected) in frames {
                let served = try Self.serve(parameters, strict: false, nulls: nulls, frame: frame)
                #expect(served.arguments["p"] == expected, "nulls \(nulls), \(frame)")
                #expect(served.valid, "nulls \(nulls), \(frame)")
            }
        }
    }

    @Test(arguments: nullStringShapes.map(\.label))
    func aLiteralNullStringStaysTheString(_ label: String) throws {
        let shape = try #require(Self.nullStringShapes.first { $0.label == label })
        for nulls in [false, true] {
            for strict in [false, true] {
                let served = try Self.serve(shape.parameters, strict: strict, nulls: nulls)
                #expect(served.arguments["p"] == .string("null"), "\(label), nulls \(nulls), strict \(strict)")
                #expect(served.valid, "\(label), nulls \(nulls), strict \(strict)")
            }
        }
    }

    /// In one tool, the parameter that lists the string "null" keeps the
    /// string and a null-only one still reads null as null.
    @Test func aMixedToolKeepsTheFixForItsNullOnlyParameter() throws {
        let parameters: [String: Any] = ["type": "object", "required": ["p", "q"], "properties": [
            "p": ["enum": ["a", "null", NSNull()]], "q": ["enum": [NSNull()]]]]
        for strict in [false, true] {
            let on = try Self.serve(parameters, strict: strict, nulls: true, names: ["p", "q"])
            #expect(on.arguments["p"] == .string("null"), "strict \(strict)")
            #expect(on.arguments["q"] == .null, "strict \(strict)")
            #expect(on.valid, "strict \(strict)")
        }
        let off = try Self.serve(parameters, strict: false, nulls: false, names: ["p", "q"])
        #expect(off.arguments["q"] == .string("null"), "off, as before the switch")
    }

    /// The stated limit: a listing reached through a `$ref` keeps the whole
    /// tool as `toolSpec()` writes it, so a null-only parameter beside it
    /// reads the text "null", as before the switch.
    @Test func aListingThroughAReferenceKeepsTheWholeTool() throws {
        let parameters: [String: Any] = ["type": "object", "required": ["p", "q"],
            "properties": ["p": ["$ref": "#/$defs/Choice"], "q": ["enum": [NSNull()]]],
            "$defs": ["Choice": ["enum": ["a", "null", NSNull()]]]]
        let on = try Self.serve(parameters, strict: false, nulls: true, names: ["p", "q"])
        #expect(on.arguments["p"] == .string("null"))
        #expect(on.arguments["q"] == .string("null"))
    }

    /// `listsNullString` finds a listed "null" string and nothing else.
    @Test func onlyAListedNullStringCounts() throws {
        func parameters(_ object: [String: Any]) throws -> MLXLMCommon.JSONValue {
            try JSONDecoder().decode(MLXLMCommon.JSONValue.self, from: JSONSerialization.data(withJSONObject: object))
        }
        for shape in Self.nullStringShapes {
            #expect(ToolArgumentSchemas.listsNullString(try parameters(shape.parameters)), "\(shape.label)")
        }
        for shape in Self.shapes {
            #expect(!ToolArgumentSchemas.listsNullString(try parameters(shape.parameters)), "\(shape.label)")
        }
        // A string default or example "null" is not a listed value.
        #expect(!ToolArgumentSchemas.listsNullString(try parameters(["type": "object",
            "properties": ["p": ["type": "string", "default": "null", "examples": ["null"]]]])))
    }
}
