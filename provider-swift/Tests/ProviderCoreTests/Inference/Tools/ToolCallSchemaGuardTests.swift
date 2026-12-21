// Copyright © 2026 Eigen Labs.

import Foundation
import Jinja
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

private typealias GuardValue = MLXLMCommon.JSONValue

/// No call leaves with arguments OpenRouter's Draft 7 validator would count as
/// a schema mismatch (`ToolCallSchemaGuard`). The cases are the TC harness's
/// observed Gemma 4 misses on signed 0.10.28 (`agents/TC/runs`).
@Suite("Tool call schema guard", .serialized)
struct ToolCallSchemaGuardTests {
    private static func body(_ parameters: String, choice: String? = nil, name: String = "f") -> Data {
        var fields = [
            #""model":"gemma-4-26b-qat-4bit","messages":[{"role":"user","content":"go"}]"#,
            #""tools":[{"type":"function","function":{"name":""# + name + #"","parameters":"# + parameters + "}}]",
        ]
        if let choice { fields.append(#""tool_choice":"# + choice) }
        return Data(("{" + fields.joined(separator: ",") + "}").utf8)
    }

    private static func prepared(_ body: Data, modelType: String = "gemma4_text") throws
        -> ToolChoicePromptPolicy.Prepared
    {
        let inbound = try ProviderLoop.decodeInboundChatRequest(body)
        var prepared = try ToolChoicePromptPolicy.prepare(inbound.request, modelType: modelType)
        prepared = prepared.withDeclaredTools(inbound.extensions.templateControls.declaredTools, modelType: modelType)
        prepared.guardModelID = inbound.request.model
        prepared.guardModelType = modelType
        return prepared
    }

    private static func call(_ arguments: [String: GuardValue], name: String = "f") -> ToolCall {
        ToolCall(function: .init(name: name, arguments: arguments))
    }

    private static let openAPI = #"{"type":"object","properties":{"name":{"type":"string","nullable":true},"#
        + #""age":{"type":"integer","nullable":true,"minimum":13}},"required":["name","age"]}"#
    private static let union = #"{"type":"object","properties":{"name":{"type":["string","null"]},"#
        + #""age":{"anyOf":[{"type":"integer"},{"type":"null"}]}},"required":["name","age"]}"#
    private static let workout = #"{"type":"object","properties":{"started_at":{"type":"string","format":"date-time"},"#
        + #""kind":{"type":"string","enum":["run","ride"]},"minutes":{"type":"integer","minimum":1},"#
        + #""note":{"type":"string"}},"required":["started_at","kind"],"additionalProperties":false}"#

    @Test(arguments: ["qwen3_5", "qwen4_moe"])
    func typelessQwenPropertyPreservesNonStrings(modelType: String) throws {
        try ToolCallSchemaGuard.$enabled.withValue(true) {
            let model = modelType == "qwen3_5" ? "EigenLabs/Qwen3.5-9B-MLX-4bit-mtp" : Qwen4ModelIdentity.qwen4MoERegistryModelID
            let body = StrictToolFixture.body(tools: GeneratedJSONNestingTests.anyTool, model: model)
            let prepared = try Self.prepared(Data(body.utf8), modelType: modelType)
            for value in [GuardValue.object(["v": .int(42)]), .int(42)] {
                let call = Self.call(["data": value], name: "save")
                var calls = try ToolCallSchemaGuard.settle([call], prepared: prepared, modelID: model,
                    modelType: modelType, responseStarted: false)
                _ = try ToolConstraintValidation.validateWithheld(&calls, prepared: prepared, cutAtLimit: false)
                #expect(calls.map(\.function.name) == ["save"])
                #expect(calls.first?.function.arguments["data"] == value)
            }
        }
    }

    // MARK: - Switches

    @Test func theSwitchesDefaultOnAndReachTheLaunchdJob() {
        #expect(ToolCallSchemaGuard.environmentKey == "DARKBLOOM_TOOL_CALL_SCHEMA_GUARD")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolCallSchemaGuard.environmentKey))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolCallSchemaGuard.draft7NullableEnvironmentKey))
        if ProcessInfo.processInfo.environment[ToolCallSchemaGuard.environmentKey] == nil {
            #expect(ToolCallSchemaGuard.enabled)
        }
        #expect(ToolCallSchemaGuard.nullableSetting(nil) == .types(["gemma4", "gemma4_text", "qwen4_moe",
            "qwen4_moe_text", "qwen4_exp", "qwen4_exp_text"]))
        #expect(ToolCallSchemaGuard.nullableSetting(" OFF ") == .none)
        #expect(ToolCallSchemaGuard.nullableSetting("all") == .all)
        #expect(ToolCallSchemaGuard.nullableSetting("qwen4_moe, gemma4") == .types(["qwen4_moe", "gemma4"]))
        ToolCallSchemaGuard.$draft7NullableSetting.withValue(.types(["gemma4_text"])) {
            #expect(ToolCallSchemaGuard.readsDraft7Nullable(modelType: "gemma4_text"))
            #expect(!ToolCallSchemaGuard.readsDraft7Nullable(modelType: "qwen4_moe"))
            #expect(!ToolCallSchemaGuard.readsDraft7Nullable(modelType: nil))
        }
    }

    // MARK: - Draft 7 `nullable`

    @Test func openAPINullableNeverAdmitsNullForGemma() throws {
        let prepared = try Self.prepared(Self.body(Self.openAPI))
        let outcome = ToolCallSchemaGuard.check(Self.call(["name": .null, "age": .null]), prepared: prepared,
                                                modelType: "gemma4_text")
        #expect(outcome == .fail(.nullable))
        // Off the Draft 7 list, `nullable` keeps admitting null.
        ToolCallSchemaGuard.$draft7NullableSetting.withValue(.none) {
            #expect(ToolCallSchemaGuard.check(Self.call(["name": .null, "age": .null]), prepared: prepared,
                                              modelType: "gemma4_text") == .pass(Self.call(["name": .null, "age": .null])))
        }
    }

    @Test func coordinatorRenderingLeavesTheDraft7SchemaIntact() throws {
        let body = Self.body(#"{"type":"object","properties":{"x":{"type":["string","null"],"default":null,"enum":[null,"yes"]}},"required":["x"]}"#)
        let inbound = try ProviderLoop.decodeInboundChatRequest(body)
        let prepared = try Self.prepared(body, modelType: "qwen3_5")
        let local = inbound.extensions.templateControls
        func rendered(_ controls: ChatTemplateControls) throws -> String {
            let input = try ProviderPromptContractPipeline.templateInput(prepared: prepared,
                request: inbound.request, modelType: "qwen3_5", templateControls: controls)
            return try Template("{{ tools | tojson }}").render(["tools": try Jinja.Value(any: #require(input.tools))])
                .replacingOccurrences(of: " ", with: "")
        }
        for controls in [local.servingCoordinatorRequest(planned: true), local.servingCoordinatorRequest(planned: false, counted: true)] {
            let text = try rendered(controls)
            #expect(!text.contains("default"))
            #expect(text.contains(#""enum":["yes"]"#))
            // Qwen's template normalizer expresses the union as nullable.
            #expect(text.contains(#""type":"string""#))
            #expect(text.contains(#""nullable":true"#))
        }
        #expect(try rendered(local).contains(#""default":null"#))
        let call = Self.call(["x": .null])
        #expect(ToolCallSchemaGuard.check(call, prepared: prepared, modelType: "qwen3_5") == .pass(call))
    }

    @Test func aDeclaredNullUnionStillAdmitsNull() throws {
        let prepared = try Self.prepared(Self.body(Self.union))
        let call = Self.call(["name": .null, "age": .null])
        #expect(ToolCallSchemaGuard.check(call, prepared: prepared, modelType: "gemma4_text") == .pass(call))
    }

    @Test func gemmaIntegerCostIsScopedToGrammarCompilation() throws {
        for extra in ["", #","label":{"type":"string","pattern":"^a"}"#] {
            let parameters = #"{"type":"object","properties":{"count":{"type":"integer","minimum":37}"#
                + extra + #"},"required":["count"]}"#
            let prepared = try Self.prepared(Self.body(parameters))
            let held = try #require(ToolCallSchemaGuard.grammarTools(for: prepared, modelType: "gemma4_text"))
            #expect(!ToolConstraintSchemaCompiler.gemmaIntegerCost)
            guard case .object(let properties, _, _) = try #require(held.compiled.first).parameters,
                  case .boundedInteger(37, nil, false) = properties.first(where: { $0.name == "count" })?.schema
            else { Issue.record("lost the one-sided integer bound"); return }
            #expect(held.widened == !extra.isEmpty)
        }
    }

    @Test func theGemmaGrammarReadsNullableAsDraft7() throws {
        let prepared = try Self.prepared(Self.body(Self.openAPI, choice: #""required""#))
        let held = try #require(ToolCallSchemaGuard.grammarTools(for: prepared, modelType: "gemma4_text"))
        guard case .object(let properties, _, _) = try #require(held.compiled.first).parameters else {
            Issue.record("parameters did not compile to an object"); return
        }
        for property in properties { #expect(!property.schema.nullable, "\(property.name)") }
        // A declared null union keeps its null branch through the widened rewrite.
        let unionPrepared = try Self.prepared(Self.body(Self.union, choice: #""required""#))
        let unionHeld = try #require(ToolCallSchemaGuard.grammarTools(for: unionPrepared, modelType: "gemma4_text"))
        guard case .object(let unionProperties, _, _) = try #require(unionHeld.compiled.first).parameters else {
            Issue.record("parameters did not compile to an object"); return
        }
        for property in unionProperties { #expect(property.schema.nullable, "\(property.name)") }
        // Response formats and other paths still read `nullable` (unchanged).
        let schema = try JSONDecoder().decode(GuardValue.self, from: Data(
            #"{"type":"object","properties":{"name":{"type":"string","nullable":true}},"required":["name"]}"#.utf8))
        guard case .object(let plain, _, _) = try ToolConstraintSchemaCompiler.compileResponseSchema(schema) else {
            Issue.record("response schema did not compile"); return
        }
        let allNullable = plain.allSatisfy { $0.schema.nullable }
        #expect(allNullable)
    }

    // MARK: - Repairs

    @Test func aMissingOptionalAndAnUndeclaredKeyAreRepaired() throws {
        let prepared = try Self.prepared(Self.body(Self.workout))
        let outcome = ToolCallSchemaGuard.check(
            Self.call(["started_at": .string("2026-12-20T07:15:00Z"), "kind": .string("run"), "note": .null,
                       "distance": .int(5)]), prepared: prepared, modelType: "gemma4_text")
        guard case .repaired(let repaired, _) = outcome else { Issue.record("not repaired: \(outcome)"); return }
        #expect(repaired.function.arguments == ["started_at": .string("2026-12-20T07:15:00Z"), "kind": .string("run")])
    }

    @Test func exactLiteralsAndEnumCaseAreRepaired() throws {
        let prepared = try Self.prepared(Self.body(Self.workout))
        let outcome = ToolCallSchemaGuard.check(
            Self.call(["started_at": .string("2026-12-20T07:15:00+01:00"), "kind": .string("Ride"),
                       "minutes": .string("90")]), prepared: prepared, modelType: "gemma4_text")
        guard case .repaired(let repaired, _) = outcome else { Issue.record("not repaired: \(outcome)"); return }
        #expect(repaired.function.arguments["kind"] == .string("ride"))
        #expect(repaired.function.arguments["minutes"] == .int(90))
    }

    @Test func meaningChangingFixesAreNeverMade() throws {
        let prepared = try Self.prepared(Self.body(Self.workout))
        // No offset: appending one would invent a time zone.
        #expect(ToolCallSchemaGuard.check(Self.call(["started_at": .string("2026-12-18T12:00:00"),
            "kind": .string("ride")]), prepared: prepared, modelType: "gemma4_text") == .fail(.format))
        // A required key cannot be dropped; a bound cannot be clamped.
        #expect(ToolCallSchemaGuard.check(Self.call(["kind": .string("ride")]), prepared: prepared,
            modelType: "gemma4_text") == .fail(.required))
        #expect(ToolCallSchemaGuard.check(Self.call(["started_at": .string("2026-12-18T12:00:00Z"),
            "kind": .string("ride"), "minutes": .int(0)]), prepared: prepared, modelType: "gemma4_text") == .fail(.bounds))
        // Two enum members equal but for case: no unique match.
        let ambiguous = try Self.prepared(Self.body(#"{"type":"object","properties":{"u":{"enum":["C","c"]}}}"#))
        #expect(ToolCallSchemaGuard.check(Self.call(["u": .string("K")]), prepared: ambiguous,
            modelType: "gemma4_text") == .fail(.enumeration))
        // A string that is not exactly the literal stays a string.
        #expect(ToolCallSchemaGuard.check(Self.call(["started_at": .string("2026-12-18T12:00:00Z"),
            "kind": .string("ride"), "minutes": .string("90 min")]), prepared: prepared,
            modelType: "gemma4_text") == .fail(.type))
    }

    @Test func aRepeatedKeyKeepsTheLastAsAJSONParserDoes() throws {
        let prepared = try Self.prepared(Self.body(#"{"type":"object","properties":{"n":{"type":"integer"}}}"#))
        let call = ToolCall(function: try .init(name: "f", argumentPairs: [
            .init(name: "n", value: .int(1)), .init(name: "n", value: .string("x"))]))
        #expect(ToolCallSchemaGuard.check(call, prepared: prepared, modelType: "gemma4_text") == .fail(.duplicateKey))
        let fine = ToolCall(function: try .init(name: "f", argumentPairs: [
            .init(name: "n", value: .string("x")), .init(name: "n", value: .int(2))]))
        guard case .repaired(let repaired, .duplicateKey) = ToolCallSchemaGuard.check(fine, prepared: prepared,
            modelType: "gemma4_text") else { Issue.record("not repaired"); return }
        #expect(String(decoding: try repaired.function.encodedArguments(), as: UTF8.self) == #"{"n":2}"#)
    }

    @Test func jsonNumberSpellingIsExact() {
        for good in ["0", "-1", "12", "1.5", "-0.25", "1e3", "2E-4"] { #expect(ToolCallSchemaGuard.isJSONNumber(good), "\(good)") }
        for bad in ["", "01", "+1", "1.", ".5", "1e", "NaN", "Infinity", "0x10", " 1", "1 "] {
            #expect(!ToolCallSchemaGuard.isJSONNumber(bad), "\(bad)")
        }
    }

    // MARK: - Settling: refuse before start, drop after, never send

    @Test func aBrokenAutoCallIsRefusedBeforeTheResponseStarts() throws {
        let prepared = try Self.prepared(Self.body(Self.workout))
        ToolCallSchemaCounters.shared.reset()
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolCallSchemaGuard.settle([Self.call(["kind": .string("ride")])], prepared: prepared,
                modelID: "gemma-4-26b-qat-4bit", modelType: "gemma4_text", responseStarted: false)
        }
        #expect(ToolCallSchemaCounters.shared.snapshot[.init(model: "gemma-4-26b-qat-4bit", cause: .required,
                                                             action: .refused)] == 1)
    }

    @Test func aBrokenAutoCallIsDroppedAfterTheResponseStarted() throws {
        let prepared = try Self.prepared(Self.body(Self.workout))
        ToolCallSchemaCounters.shared.reset()
        let good = Self.call(["started_at": .string("2026-12-18T12:00:00Z"), "kind": .string("ride")])
        let kept = try ToolCallSchemaGuard.settle([Self.call(["kind": .string("ride")]), good], prepared: prepared,
            modelID: "gemma-4-26b-qat-4bit", modelType: "gemma4_text", responseStarted: true)
        #expect(kept == [good])
        #expect(ToolCallSchemaCounters.shared.snapshot[.init(model: "gemma-4-26b-qat-4bit", cause: .required,
                                                             action: .dropped)] == 1)
        #expect(ToolCallSchemaCounters.shared.prometheusMetrics.contains(
            #"darkbloom_tool_call_schema_failures_total{model="gemma-4-26b-qat-4bit",cause="required",action="dropped"} 1"#))
    }

    @Test func aForcedChoiceKeepsItsRefusalAfterStart() throws {
        let prepared = try Self.prepared(Self.body(Self.workout, choice: #""required""#))
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolCallSchemaGuard.settle([Self.call(["kind": .string("ride")])], prepared: prepared,
                modelID: nil, modelType: "gemma4_text", responseStarted: true)
        }
    }

    @Test func anUndeclaredNameIsNeverSent() throws {
        let prepared = try Self.prepared(Self.body(Self.workout))
        #expect(ToolCallSchemaGuard.check(Self.call([:], name: "g"), prepared: prepared, modelType: "gemma4_text")
            == .fail(.undeclaredName))
    }

    @Test func offRestoresCallsAsGenerated() throws {
        let prepared = try Self.prepared(Self.body(Self.workout))
        let bad = Self.call(["kind": .string("ride")])
        let kept = try ToolCallSchemaGuard.$enabled.withValue(false) {
            try ToolCallSchemaGuard.settle([bad], prepared: prepared, modelID: nil, modelType: "gemma4_text",
                responseStarted: true)
        }
        #expect(kept == [bad])
        ToolCallSchemaGuard.$enabled.withValue(false) {
            #expect(prepared.returnsAutoCallsAsGenerated(afterResponseStarted: true))
        }
        #expect(!prepared.returnsAutoCallsAsGenerated(afterResponseStarted: true))
    }

    // MARK: - The whole validator under the guard: after start too

    @Test func autoCallsAreValidatedAfterTheResponseStarted() throws {
        let prepared = try Self.prepared(Self.body(Self.workout))
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([Self.call(["kind": .string("ride")])], prepared: prepared,
                responseStarted: true)
        }
    }

    @Test func autoCallsDoNotStreamUncheckedUnderTheGuard() throws {
        var request = try ProviderLoop.decodeInboundChatRequest(Self.body(Self.workout)).request
        request.streamToolCallDeltas = true
        var prepared = try Self.prepared(Self.body(Self.workout))
        prepared.clientStreams = true
        prepared.validatesAutoCallsBeforeStart = true
        let handler = try #require(try ToolStreamPreparation.makeHandler(request: request, prepared: prepared,
            modelType: "gemma4_text", streamToolCalls: true, gemmaAutoToolGrammar: true))
        #expect(!handler.streamsCalls)
        // Off: a covered Gemma 4 request streams its deltas, as before.
        let plainBody = Self.body(#"{"type":"object","properties":{"city":{"type":"string"}}}"#)
        var covered = try Self.prepared(plainBody)
        covered.clientStreams = true
        covered.validatesAutoCallsBeforeStart = true
        var coveredRequest = try ProviderLoop.decodeInboundChatRequest(plainBody).request
        coveredRequest.streamToolCallDeltas = true
        let legacy = try ToolCallSchemaGuard.$enabled.withValue(false) {
            try ToolStreamPreparation.makeHandler(request: coveredRequest, prepared: covered,
                modelType: "gemma4_text", streamToolCalls: true, gemmaAutoToolGrammar: true)
        }
        #expect(try #require(legacy).streamsCalls)
    }

    /// A required string declared with OpenAPI `nullable` takes the empty
    /// string for a null under Draft 7 (Qwen's parser reads a `null`/`None`
    /// text as null there): a valid call instead of a refusal. A null union
    /// keeps its null; a nullable integer's null is not invented away.
    @Test("a null only OpenAPI nullable admitted on a string is read as the empty string")
    func openAPINullableStringNullIsRepaired() {
        let schema: GuardValue = .object([
            "type": .string("object"),
            "properties": .object([
                "name": .object(["type": .string("string"), "nullable": .bool(true)]),
                "age": .object(["type": .string("integer"), "nullable": .bool(true)]),
                "tag": .object(["type": .array([.string("string"), .string("null")])]),
            ]),
            "required": .array([.string("name"), .string("age"), .string("tag")]),
        ])
        let call: GuardValue = .object(["name": .null, "age": .null, "tag": .null])
        #expect(ToolCallSchemaGuard.repair(call, schema: schema, draft7: true, depth: 0)
            == .object(["name": .string(""), "age": .null, "tag": .null]))
        #expect(ToolCallSchemaGuard.repair(call, schema: schema, draft7: false, depth: 0) == call)
    }

    /// The guard decides a format however long the value: an email whose
    /// local part a grammar's loop ran past cfworker's 64 bytes is refused,
    /// where the general check leaves a value over 4 KiB unasserted.
    @Test("the guard decides a format past the general 4 KiB bound")
    func theGuardDecidesLongFormats() {
        let schema: GuardValue = .object([
            "type": .string("object"),
            "properties": .object(["to": .object(["type": .string("string"), "format": .string("email")])]),
        ])
        let long = String(repeating: "monoptery-", count: 600) + "x@example.com"
        #expect(ToolConstraintValidation.formatAssertionSatisfied(long, format: "email") == nil)
        #expect(!ToolCallSchemaGuard.satisfies(["to": .string(long)], schema: schema, draft7: true))
        #expect(ToolCallSchemaGuard.diagnose(.object(["to": .string(long)]), schema: schema, draft7: true) == .format)
        #expect(ToolCallSchemaGuard.satisfies(["to": .string("kai@example.com")], schema: schema, draft7: true))
    }
}
