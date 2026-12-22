// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// A forced call whose schema falls outside the compiled subset is served on
/// Qwen 3.5–3.8, Qwen4, Nemotron and MiMo, and held to a widened grammar on
/// Gemma 4, Inkling 2 and GPT-OSS (`ForcedToolWiden`), not refused.
@Suite("Forced tool choice outside the compiled schema subset")
struct ForcedToolWidenTests {
    private typealias F = StrictToolFixture

    /// QUAL's bh20261204 tools: a numeric bound and string patterns.
    static let tools = #"""
    [{"type":"function","function":{"name":"get_weather","parameters":{"type":"object",
      "properties":{"city":{"type":"string"},"unit":{"type":"string","enum":["celsius","fahrenheit"]}},
      "required":["city"]}}},
     {"type":"function","function":{"name":"convert_currency","parameters":{"type":"object",
      "properties":{"amount":{"type":"number","minimum":0},
                    "from":{"type":"string","pattern":"^[A-Z]{3}$"},"to":{"type":"string","pattern":"^[A-Z]{3}$"}},
      "required":["amount","from","to"]}}}]
    """#

    static let named = #"{"type":"function","function":{"name":"convert_currency"}}"#
    static let choices = [#""required""#, named]
    static let servedTypes = ["qwen3_5", "qwen3_5_moe", "qwen4_moe", "nemotron_h", "mimo_v2"]
    /// Grammar families: a model id and type each.
    static let grammarFamilies = [("gemma-4-26b-qat-4bit", "gemma4"), ("gpt-oss-20b", "gpt_oss"),
                                  (Inkling2ModelIdentity.upstreamModelID, Inkling2ModelIdentity.modelType)]

    static func call(amount: String, from: String, to: String) -> String {
        "<tool_call>\n<function=convert_currency>\n<parameter=amount>\n\(amount)\n</parameter>\n"
            + "<parameter=from>\n\(from)\n</parameter>\n<parameter=to>\n\(to)\n</parameter>\n</function>\n</tool_call>"
    }

    /// Each schema shape QUAL's fuzz saw refused, as one tool's parameters.
    static let refusedShapes: [String] = [
        #"{"type":"object","properties":{"v":{"anyOf":[{"type":"string"},{"type":"integer"}]}}}"#,
        #"{"type":"object","properties":{"v":{"oneOf":[{"type":"string"},{"type":"null"}]}}}"#,
        #"{"type":"object","properties":{"v":{"allOf":[{"type":"string"},{"minLength":1}]}}}"#,
        #"{"type":"object","properties":{"v":{"type":"string","pattern":"^[a-z]+$"}}}"#,
        #"{"type":"object","properties":{"v":{"type":"string","format":"date-time"}}}"#,
        #"{"type":"object","properties":{"v":{"type":"string","minLength":2,"maxLength":8}}}"#,
        #"{"type":"object","properties":{"v":{"type":"integer","minimum":1,"maximum":9}}}"#,
        #"{"type":"object","properties":{"v":{"type":"number","exclusiveMinimum":0}}}"#,
        #"{"type":"object","properties":{"v":{"type":"number","enum":[1.5,2.5]}}}"#,
        #"{"type":"object","properties":{"v":{"type":"array","items":{"type":"string"},"maxItems":40}}}"#,
        #"{"type":"object","properties":{"δ_value":{"type":"string"}}}"#,
        #"{"type":"object","properties":{"geo.lat":{"type":"number"}}}"#,
        #"{"type":"object","properties":{"$ref_id":{"type":"string"}}}"#,
        #"{"type":"object","properties":{"@type":{"type":"string"}}}"#,
        #"{"type":"object","properties":{"v":{"type":"object","additionalProperties":{"type":"integer"}}}}"#,
    ]

    @Test(arguments: servedTypes)
    func forcedChoiceOutsideTheSubsetIsServed(modelType: String) throws {
        for choice in Self.choices {
            let (request, prepared) = try F.prepared(F.body(tools: Self.tools, choice: choice), modelType: modelType)
            #expect(prepared.compiledTools == nil && prepared.forcedSchemaUncompiled, "\(modelType) \(choice)")
            #expect(prepared.requiresToolCall)
            guard modelType.hasPrefix("qwen3_5") else { continue }
            // Served: the call the model writes comes back, in or out of the schema.
            for content in [Self.call(amount: "12.5", from: "USD", to: "EUR"),
                            Self.call(amount: "-5", from: "usd", to: "EUR")] {
                let calls = try F.calls(content, request, prepared, modelType: modelType)
                #expect(calls.map(\.function.name) == ["convert_currency"], "\(modelType) \(choice)")
            }
        }
    }

    @Test func switchedOffTheRequestIsRefusedAsBefore() throws {
        for choice in Self.choices {
            let body = F.body(tools: Self.tools, choice: choice)
            try ForcedToolWiden.$override.withValue(false) {
                #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                    _ = try F.prepared(body, modelType: "qwen3_5")
                }
                for (model, type) in Self.grammarFamilies {
                    #expect(throws: MultiModelBatchSchedulerEngineError.self, "\(type)") {
                        _ = try F.prepared(F.body(tools: Self.tools, choice: choice, model: model), modelType: type)
                    }
                }
            }
        }
    }

    /// Gemma 4, GPT-OSS and Inkling 2 hold the forced call with their
    /// grammar over the widened declaration: the tool that compiles keeps its
    /// schema, the other loses only what the subset cannot spell (its
    /// `minimum` and `pattern`), its types and required keys kept.
    @Test func grammarFamiliesHoldAWidenedDeclaration() throws {
        for (model, type) in Self.grammarFamilies {
            for choice in Self.choices {
                let prepared = try F.prepared(F.body(tools: Self.tools, choice: choice, model: model), modelType: type).1
                #expect(prepared.forcedSchemaWidened && !prepared.forcedSchemaUncompiled, "\(type) \(choice)")
                let compiled = try #require(prepared.compiledTools, "\(type)")
                let currency = try #require(compiled.first { $0.name == "convert_currency" })
                let text = String(describing: currency.parameters)
                #expect(!text.contains("pattern") && !text.contains("minimum"), "\(type): \(text)")
                #expect(text.contains("amount") && text.contains("from") && text.contains("to"))
                if choice == Self.choices[0] {
                    #expect(compiled.map(\.name).sorted() == ["convert_currency", "get_weather"])
                }
            }
        }
        // An untyped property (`{}`) compiles as written, as before: the
        // widening is not involved.
        let open = #"[{"type":"function","function":{"name":"f","parameters":{"type":"object","#
            + #""properties":{"v":{}},"required":["v"]}}}]"#
        for (model, type) in Self.grammarFamilies {
            let prepared = try F.prepared(F.body(tools: open, choice: #""required""#, model: model), modelType: type).1
            #expect(!prepared.forcedSchemaWidened && prepared.compiledTools != nil, "\(type)")
        }
    }

    /// Under the widened grammar, a call outside the declaration leaves as
    /// generated unless its function is `strict` or it was cut off. Gemma 4
    /// with its argument checks on (`GemmaToolArgumentChecks`, the default)
    /// holds such a call to the declaration as sent and refuses a miss before
    /// any byte; with them off it leaves as generated, as before.
    @Test func aWidenedCallIsHeldToTheDeclarationOnlyWhenStrict() throws {
        let miss = ToolCall(function: .init(name: "convert_currency",
            arguments: ["amount": .int(-5), "from": .string("usd"), "to": .string("EUR")]))
        let fits = ToolCall(function: .init(name: "convert_currency",
            arguments: ["amount": .double(12.5), "from": .string("USD"), "to": .string("EUR")]))
        let strictTools = Self.tools.replacingOccurrences(
            of: #""name":"convert_currency","#, with: #""name":"convert_currency","strict":true,"#)
        for (model, type) in Self.grammarFamilies {
            let loose = try F.prepared(F.body(tools: Self.tools, choice: Self.named, model: model), modelType: type).1
            // Only Gemma 4 asserts its arguments by default; the other families keep the old rule.
            #expect(loose.assertsGemmaArgumentFormats == (type == "gemma4"), "\(type)")
            if loose.assertsGemmaArgumentFormats {
                #expect(throws: (any Error).self, "\(type)") { try ToolConstraintValidation.validate([miss], prepared: loose) }
                let off = try GemmaToolArgumentChecks.$enabled.withValue(false) {
                    try F.prepared(F.body(tools: Self.tools, choice: Self.named, model: model), modelType: type).1
                }
                try ToolConstraintValidation.validate([miss], prepared: off)
            } else {
                try ToolConstraintValidation.validate([miss], prepared: loose)
            }
            #expect(throws: (any Error).self) { try ToolConstraintValidation.validate([miss], prepared: loose, truncated: true) }
            let strict = try F.prepared(F.body(tools: strictTools, choice: Self.named, model: model), modelType: type).1
            #expect(strict.forcedSchemaWidened, "\(type)")
            #expect(throws: (any Error).self) { try ToolConstraintValidation.validate([miss], prepared: strict) }
            try ToolConstraintValidation.validate([fits], prepared: strict)
        }
    }

    @Test func everyRefusedShapeIsServed() throws {
        for (index, parameters) in Self.refusedShapes.enumerated() {
            let tools = #"[{"type":"function","function":{"name":"f","parameters":"# + parameters + "}}]"
            for choice in [#""required""#, #"{"type":"function","function":{"name":"f"}}"#] {
                let body = F.body(tools: tools, choice: choice)
                let prepared = try F.prepared(body, modelType: "qwen3_5").1
                #expect(prepared.forcedSchemaUncompiled, "shape \(index)")
                try ForcedToolWiden.$override.withValue(false) {
                    #expect(throws: MultiModelBatchSchedulerEngineError.self, "shape \(index)") {
                        _ = try F.prepared(body, modelType: "qwen3_5")
                    }
                }
            }
        }
    }

    /// The name, presence and cardinality hold as for every forced call; a
    /// `strict` function's arguments are held to its schema.
    @Test func theCallItselfIsStillForcedAndStrictArgumentsHeld() throws {
        let (_, prepared) = try F.prepared(F.body(tools: Self.tools, choice: Self.named), modelType: "qwen3_5")
        let miss = ToolCall(function: .init(name: "convert_currency",
            arguments: ["amount": .int(-5), "from": .string("usd"), "to": .string("EUR")]))
        try ToolConstraintValidation.validate([miss], prepared: prepared)
        #expect(throws: (any Error).self) { try ToolConstraintValidation.validate([], prepared: prepared) }
        let other = ToolCall(function: .init(name: "get_weather", arguments: ["city": .string("Rome")]))
        #expect(throws: (any Error).self) { try ToolConstraintValidation.validate([other], prepared: prepared) }
        // Cut off at the token limit, a call is held to its schema.
        #expect(throws: (any Error).self) {
            try ToolConstraintValidation.validate([miss], prepared: prepared, truncated: true)
        }
        let strictTools = Self.tools.replacingOccurrences(
            of: #""name":"convert_currency","#, with: #""name":"convert_currency","strict":true,"#)
        let strict = try F.prepared(F.body(tools: strictTools, choice: Self.named), modelType: "qwen3_5").1
        #expect(strict.forcedSchemaUncompiled)
        #expect(throws: (any Error).self) { try ToolConstraintValidation.validate([miss], prepared: strict) }
        let fits = ToolCall(function: .init(name: "convert_currency",
            arguments: ["amount": .double(12.5), "from": .string("USD"), "to": .string("EUR")]))
        try ToolConstraintValidation.validate([fits], prepared: strict)
    }

    @Test func theSwitchIsForwardedAndReadsTheOffWords() {
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ForcedToolWiden.environmentKey))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains("DARKBLOOM_TOOL_PARSER_FIXES"))
        #expect(ForcedToolWiden.enabled(in: [:]))
        for off in ["0", "false", " OFF ", "no"] {
            #expect(!ForcedToolWiden.enabled(in: [ForcedToolWiden.environmentKey: off]))
        }
    }
}
