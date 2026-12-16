// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Deterministic fuzz over the Gemma 4 and Qwen 4 tool-call grammars: generated
/// schemas, valid values the grammar and parser must both accept, and
/// schema-invalid values the grammar must refuse (no invalid call admitted).
@Suite("T5 fuzz: Gemma 4 and Qwen 4 generated tool-call schemas")
struct ToolCallFuzzGrammarTests {

    @Test(arguments: AdversarialFuzzSeeds.seeds)
    func gemmaGeneratedSchemasNeverAdmitSchemaInvalidCalls(seed: UInt64) throws {
        var generator = FuzzSchemaGenerator(seed: seed)
        for iteration in 0..<20 {
            let shape = generator.parameters()
            let tools = [FuzzSupport.tool(name: "fuzz_tool", schema: shape)]
            let constraint = try FuzzSupport.gemmaConstraint(tools: tools)
            let request = FuzzSupport.gemmaRequest(tools: tools)
            let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4_text")

            for valueIndex in 0..<2 {
                let value = generator.value(shape)
                let frame = FuzzSupport.gemmaFrame(name: "fuzz_tool", value: value)
                let label = "seed \(seed) iteration \(iteration) valid \(valueIndex): \(frame)"
                #expect(ToolConstraintValidation.satisfies(value.jsonValue, jsonSchema: shape.jsonSchema),
                        "the generator emitted a schema-invalid valid value: \(label)")
                #expect(FuzzSupport.gemmaAccepts(frame, constraint: constraint),
                        "Gemma grammar refused a schema-valid call: \(label)")
                guard valueIndex == 0 else { continue }
                let handler = try #require(try ToolStreamPreparation.makeHandler(
                    request: request, prepared: prepared, modelType: "gemma4_text", streamToolCalls: false))
                _ = handler.processChunk(frame)
                let calls = handler.finish()
                #expect(handler.parseFailureCount == 0, "Gemma parser failed: \(label)")
                #expect(calls.count == 1, "Gemma parser call count: \(label)")
                if let call = calls.first {
                    #expect(call.function.name == "fuzz_tool", Comment(rawValue: label))
                    #expect(ToolConstraintValidation.satisfies(
                        .object(call.function.arguments), jsonSchema: shape.jsonSchema),
                        "Gemma parser produced schema-invalid arguments: \(label)")
                }
            }

            if let invalid = generator.invalidValue(shape) {
                let frame = FuzzSupport.gemmaFrame(name: "fuzz_tool", value: invalid)
                let label = "seed \(seed) iteration \(iteration) invalid: \(frame)"
                #expect(!ToolConstraintValidation.satisfies(invalid.jsonValue, jsonSchema: shape.jsonSchema),
                        "the generator emitted a schema-valid invalid value: \(label)")
                #expect(!FuzzSupport.gemmaAccepts(frame, constraint: constraint),
                        "Gemma grammar admitted a schema-invalid call: \(label)")
            }
        }
    }

    @Test(arguments: AdversarialFuzzSeeds.seeds)
    func qwen4GeneratedSchemasNeverAdmitSchemaInvalidCalls(seed: UInt64) throws {
        var generator = FuzzSchemaGenerator(seed: seed)
        for iteration in 0..<20 {
            let shape = generator.parameters()
            let toolsJSON = FuzzSupport.toolsJSON(name: "fuzz_tool", schema: shape)
            let constraint = try FuzzSupport.qwen4Constraint(toolsJSON: toolsJSON)
            let body = StrictToolFixture.body(tools: toolsJSON, parallel: true, maxTokens: 512)
            let (request, prepared) = try StrictToolFixture.prepared(body, modelType: "qwen4_moe")

            for valueIndex in 0..<2 {
                let value = generator.value(shape)
                let frame = FuzzSupport.qwenFrame(name: "fuzz_tool", value: value)
                let label = "seed \(seed) iteration \(iteration) valid \(valueIndex): \(frame)"
                #expect(ToolConstraintValidation.satisfies(value.jsonValue, jsonSchema: shape.jsonSchema),
                        "the generator emitted a schema-invalid valid value: \(label)")
                #expect(FuzzSupport.qwen4Walk(frame, constraint: constraint) != nil,
                        "Qwen4 argument grammar refused a schema-valid call: \(label)")
                guard valueIndex == 0 else { continue }
                let calls = try FuzzSupport.qwenCompleteCalls(
                    frame, request: request, prepared: prepared)
                #expect(calls.count == 1, "Qwen4 parser call count: \(label)")
                if let call = calls.first {
                    #expect(call.function.name == "fuzz_tool", Comment(rawValue: label))
                    #expect(ToolConstraintValidation.satisfies(
                        .object(call.function.arguments), jsonSchema: shape.jsonSchema),
                        "Qwen4 parser produced schema-invalid arguments: \(label)")
                }
            }

            if let invalid = generator.invalidValue(shape) {
                let frame = FuzzSupport.qwenFrame(name: "fuzz_tool", value: invalid)
                let label = "seed \(seed) iteration \(iteration) invalid: \(frame)"
                #expect(!ToolConstraintValidation.satisfies(invalid.jsonValue, jsonSchema: shape.jsonSchema),
                        "the generator emitted a schema-valid invalid value: \(label)")
                #expect(FuzzSupport.qwen4Walk(frame, constraint: constraint) == nil,
                        "Qwen4 argument grammar admitted a schema-invalid call: \(label)")
            }
        }
    }
}
