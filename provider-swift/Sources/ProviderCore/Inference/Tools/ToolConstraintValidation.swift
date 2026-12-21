// Copyright © 2026 Eigen Labs.
//
// Post-parse validation shared by auto and constrained tool output. Constrained
// decoding makes failures unreachable in the supported grammar; retaining the
// validator is defense in depth and the compatibility boundary for historical
// unconstrained auto output.

import Foundation
import MLXLMCommon
import MLXLMServer

private typealias ToolArgumentJSONValue = MLXLMCommon.JSONValue

private indirect enum JSONSchemaValueIdentity: Hashable {
    case null
    case bool(Bool)
    case string([UInt32])
    case integer(Int)
    case floating(UInt64)
    case array([JSONSchemaValueIdentity])
    case object([JSONSchemaValueIdentity])
}

enum ToolConstraintValidation {
    /// `DARKBLOOM_TOOL_ARGUMENT_FORMATS`: off unless `1`, `on`, `true` or `yes`
    /// (trimmed, any letter case). On, a string's `format` is asserted as
    /// OpenRouter's tool-call validator asserts it (Draft-7,
    /// the cfworker JSON Schema validator), for the formats in `formatAssertionSatisfied`;
    /// any other format stays unasserted, as before. Off, `format` is never
    /// asserted. Read once per process; tests set `checksFormats`.
    static let formatsEnvironmentKey = "DARKBLOOM_TOOL_ARGUMENT_FORMATS"
    @TaskLocal static var checksFormats = InklingAutoCallRetry.isEnabled(
        ProcessInfo.processInfo.environment[formatsEnvironmentKey])
    /// Draft 7, as OpenRouter's tool-call validator reads it: `nullable` is
    /// no keyword, so it never admits null (`ToolCallSchemaGuard` checks
    /// tool calls under it). Response formats keep reading it.
    @TaskLocal static var draft7Nullable = false
    private static let maxFormatInputBytes = 4 * 1024
    /// The longest value a format is decided for; a longer one is not
    /// asserted. `ToolCallSchemaGuard` raises it to `guardFormatInputBytes`:
    /// the checks are linear (`CfworkerFormat`), and a value a grammar spelled
    /// past a format's own length limit (an email's 64-byte local part, which
    /// `ToolStringFormat` leaves to the check) must be refused, never passed
    /// undecided for its length.
    @TaskLocal static var formatInputLimit = maxFormatInputBytes
    static let guardFormatInputBytes = 1 << 20
    private static let maxSafePatternBytes = 128
    private static let maxSafePatternCount = 32
    private static let maxSafePatternInputBytes = 16 * 1024
    /// The `JSPatternRegex` steps one verdict spends across all of its
    /// pattern checks, compilation included; a check past what is left is
    /// undecided.
    static let maxVerdictPatternSteps = 4 * JSPatternRegex.maxSteps
    private static let maxMetadataWalkDepth = 32
    private static let exactDoubleIntegerLimit = 9_007_199_254_740_992.0

    /// `truncated`: generation stopped at `max_tokens`. A call parsed from a
    /// cut-off frame may be missing arguments, so it is held to the
    /// declarations even without `strict`. When the cut ends as `length`
    /// (`TokenLimitCutPolicy`) the forwarder completes no streamed call and
    /// drops a withheld call that fails (`validateWithheld`) instead.
    /// `responseStarted`: an event of this response already left, so a
    /// `strict` call may leave as generated (`StrictToolCallPolicy`).
    static func validate(
        _ calls: [ToolCall],
        prepared: ToolChoicePromptPolicy.Prepared,
        truncated: Bool = false,
        responseStarted: Bool = false
    ) throws {
        // Each check decides afresh: a refusal another check swallowed (a
        // probe) never leaves its note for a later refusal.
        let row = prepared.autoCallRow.flatMap { $0.admittedForResample || $0.admittedForChosenToolRetry ? $0 : nil }
        if let row {
            row.noteRefusal(formatAlone: false)
            row.noteRefusedFunction(nil)
        }
        do {
            try withArgumentChecks(of: prepared) {
                try validateCalls(calls, prepared: prepared, truncated: truncated, responseStarted: responseStarted)
            }
        } catch let failure {
            // A first attempt Gemma 4 may resample (`GemmaFormatResample`) or
            // retry on its chosen tool (`GemmaChosenToolRetry`): tell its row
            // whether `format` and `pattern` alone refused the calls (they
            // pass with neither asserted), and which one declared function
            // the refused call chose.
            if let row {
                if prepared.assertsArgumentFormats {
                    let formatAlone = (try? $checksFormats.withValue(false) {
                        try JSPatternRegex.$override.withValue(false) {
                            try validateCalls(calls, prepared: prepared, truncated: truncated, responseStarted: responseStarted)
                        }
                    }) != nil
                    row.noteRefusal(formatAlone: formatAlone)
                }
                let chosen = calls.count == 1 ? calls[0].function.name : nil
                row.noteRefusedFunction(chosen.flatMap { prepared.allowedToolNames.contains($0) ? $0 : nil })
            }
            throw failure
        }
    }

    /// Qwen4-35B-A3B, Gemma 4 and opt-in Inkling every-call checks assert
    /// a string's `format` (`checksFormats`) and a non-literal
    /// `pattern` (`JSPatternRegex.override`), as OpenRouter's validator does
    /// (`Qwen4ToolArgumentChecks`, `GemmaToolArgumentChecks`). Any other request
    /// keeps the two global switches. Response-format validation (`satisfies`)
    /// is not wrapped.
    static func withArgumentChecks<T>(
        of prepared: ToolChoicePromptPolicy.Prepared, _ body: () throws -> T
    ) rethrows -> T {
        guard prepared.assertsArgumentFormats || prepared.checksEveryInklingCall else { return try body() }
        return try $checksFormats.withValue(true) {
            try JSPatternRegex.$override.withValue(true) { try body() }
        }
    }

    private static func validateCalls(
        _ calls: [ToolCall],
        prepared: ToolChoicePromptPolicy.Prepared,
        truncated: Bool,
        responseStarted: Bool
    ) throws {
        if !prepared.allowsParallelCalls, calls.count > 1 {
            throw violation(ToolNoncomplianceCheck.parallelViolation)
        }
        switch prepared.mode {
        case .none:
            guard calls.isEmpty else {
                throw violation("tool_choice none prohibited a tool call")
            }
        case .required:
            guard !calls.isEmpty else {
                throw violation("model did not emit the required tool call")
            }
        case .named(let expected):
            guard !calls.isEmpty,
                calls.allSatisfy({ $0.function.name == expected })
            else {
                throw violation("model did not emit the named tool call")
            }
        case .auto:
            if prepared.returnsAutoCallsAsGenerated(afterResponseStarted: responseStarted), !truncated { return }
        }

        // Swift String equality alone admits canonically equivalent names
        // (for example the Kelvin sign for ASCII K). Tool identifiers are ASCII.
        if prepared.checksEveryInklingCall,
           !calls.allSatisfy({ ToolChoicePromptPolicy.isValidFunctionName($0.function.name) }) {
            throw violation(ToolNoncomplianceCheck.undeclaredNameViolation)
        }
        let allowed = prepared.allowedToolNames
        guard calls.allSatisfy({ allowed.contains($0.function.name) }) else {
            throw violation(ToolNoncomplianceCheck.undeclaredNameViolation)
        }
        // Both attempts need the bounded resolver even if only the rendered
        // tools survived. Their inferred sibling types are not authored assertions.
        let declared = prepared.declaredTools ?? (prepared.checksEveryInklingCall ? prepared.tools : nil)
        if prepared.checksEveryInklingCall, declared == nil, !calls.isEmpty {
            throw violation(ToolNoncomplianceCheck.undeclaredNameViolation)
        }
        if prepared.mode == .auto || prepared.checksEveryInklingCall, let declared {
            // `strict` auto holds a call to the caller's schema as sent. The
            // ingress normalizer fills `type: "string"` into every typeless
            // property for the chat templates (and the compiled subset infers
            // the same), but a typeless property accepts any value: that type
            // was never the caller's to enforce.
            let byName = Dictionary(
                declared.compactMap { tool -> (String, ToolArgumentJSONValue?)? in
                    let name = tool.function.name
                    if prepared.checksEveryInklingCall, !ToolChoicePromptPolicy.isValidFunctionName(name) { return nil }
                    return (name, tool.function.parameters)
                },
                uniquingKeysWith: { first, _ in first })
            for call in calls {
                guard let parameters = byName[call.function.name] else {
                    throw violation(ToolNoncomplianceCheck.undeclaredNameViolation)
                }
                guard let schema = parameters else { continue }
                let arguments = ToolArgumentJSONValue.object(call.function.arguments)
                if prepared.checksEveryInklingCall {
                    if prepared.declaredTools != nil,
                        hasUnevaluatedArgument(call, in: schema) || InklingArgumentPattern.rejects(call, schema: schema) {
                        throw violation(ToolNoncomplianceCheck.schemaViolation)
                    }
                    // Resolve evaluated branches only. A decisive alternative can
                    // settle its union without approving an unresolved sibling.
                    let work = InklingReferenceWork(authored: prepared.declaredTools != nil)
                    var patternSteps = maxVerdictPatternSteps
                    let verdict = evaluateJSONSchema(arguments, schema: schema, depth: 0, triState: true,
                        resource: InklingResource(schema), work: work, patternSteps: &patternSteps)
                    // A bounded check cannot certify a tail it never visited.
                    if verdict == .fail || (work.incomplete && verdict == .undecided) {
                        throw violation(ToolNoncomplianceCheck.schemaViolation)
                    }
                } else if !validateJSONSchema(arguments, schema: schema, depth: 0) {
                    throw violation(ToolNoncomplianceCheck.schemaViolation)
                }
            }
            return
        }
        if prepared.forcedSchemaUncompiled || prepared.forcedSchemaWidened {
            // A forced call outside the compiled subset (`ForcedToolWiden`),
            // served uncompiled or under a widened grammar: held to the
            // caller's schema as sent when its function is `strict` or the
            // call was cut off; otherwise it leaves as generated, as an
            // `auto` call without `strict` does. A Gemma 4 one whose checks
            // assert formats is held to it too while nothing has left
            // (`checksForcedCallsBeforeStart`; it did not stream), as a
            // checked `auto` call is.
            let checksBeforeStart = prepared.checksForcedCallsBeforeStart && !responseStarted
            let byName = Dictionary(
                (prepared.declaredTools ?? prepared.tools ?? []).map { ($0.function.name, $0.function) },
                uniquingKeysWith: { first, _ in first })
            for call in calls {
                guard let function = byName[call.function.name] else {
                    throw violation(ToolNoncomplianceCheck.undeclaredNameViolation)
                }
                guard function.strict == true || truncated || checksBeforeStart, let schema = function.parameters
                else { continue }
                guard validateJSONSchema(.object(call.function.arguments), schema: schema, depth: 0) else {
                    throw violation(ToolNoncomplianceCheck.schemaViolation)
                }
            }
            return
        }
        if let schemas = prepared.compiledTools {
            let byName = Dictionary(
                uniqueKeysWithValues: schemas.map { ($0.name, $0.parameters) })
            for call in calls {
                guard let schema = byName[call.function.name],
                    validate(.object(call.function.arguments), against: schema)
                else {
                    throw violation(ToolNoncomplianceCheck.schemaViolation)
                }
            }
        } else {
            let byName = Dictionary(
                uniqueKeysWithValues: (prepared.tools ?? []).map {
                    ($0.function.name, $0.function.parameters)
                })
            for call in calls {
                guard let raw = byName[call.function.name] else {
                    throw violation(ToolNoncomplianceCheck.undeclaredNameViolation)
                }
                guard let schema = raw else { continue }
                guard validateJSONSchema(
                    .object(call.function.arguments), schema: schema, depth: 0)
                else {
                    throw violation(ToolNoncomplianceCheck.schemaViolation)
                }
            }
        }
    }

    // At this root only properties can evaluate a property name. Inspect the
    // received declaration before inlining, which can remove a reference.
    private static let flatObjectKeywords: Set<String> = [
        "type", "properties", "required", "unevaluatedProperties", "$schema", "title", "description",
    ]

    private static func hasUnevaluatedArgument(_ call: ToolCall, in schema: ToolArgumentJSONValue) -> Bool {
        guard case .object(let root) = schema,
            root["unevaluatedProperties"] == .bool(false), root["type"] == .string("object"),
            case .object(let properties)? = root["properties"],
            root.keys.allSatisfy(flatObjectKeywords.contains)
        else { return false }
        switch root["$schema"] {
        case nil, .string("https://json-schema.org/draft/2019-09/schema"),
            .string("https://json-schema.org/draft/2020-12/schema"):
            // Swift may have collapsed canonically equivalent declared names
            // during decode. Only refuse names absent even under that lookup.
            return call.function.arguments.keys.contains { properties[$0] == nil }
        default:
            return false
        }
    }

    /// Whether a call returned as generated breaks the request's declaration:
    /// a function it did not declare, or arguments its schema (as the caller
    /// sent it, when known) refuses, with its local `$ref`s inlined as
    /// OpenRouter's validator resolves them. An approximation of OpenRouter's
    /// UnknownName and SchemaMismatch with this validator. When the inliner
    /// refuses the schema, a reference with a `type` beside it (the
    /// coordinator keeps a cycle so) reads as that type and the rest inline;
    /// a schema that still does not inline is checked as written, blind to
    /// its references. Telemetry only: it refuses nothing.
    static func breaksDeclaration(_ call: ToolCall, prepared: ToolChoicePromptPolicy.Prepared) -> Bool {
        guard prepared.allowedToolNames.contains(call.function.name),
            let tool = (prepared.declaredTools ?? prepared.tools)?
                .first(where: { $0.function.name == call.function.name })
        else { return true }
        guard let declared = tool.function.parameters else { return false }
        return !withArgumentChecks(of: prepared) {
            validateJSONSchema(.object(call.function.arguments), schema: inlined(declared), depth: 0)
        }
    }

    private static func inlined(_ schema: MLXLMCommon.JSONValue) -> MLXLMCommon.JSONValue {
        var budget = QwenStrictToolSchema.maximumInlinedNodes
        if let inlined = try? QwenStrictToolSchema.inlineReferences(schema, budget: &budget) { return inlined }
        let hinted = typedReferencesRead(schema, depth: 0)
        budget = QwenStrictToolSchema.maximumInlinedNodes
        return (try? QwenStrictToolSchema.inlineReferences(hinted, budget: &budget)) ?? hinted
    }

    /// `schema` with each reference node's `$ref` dropped when a type stands
    /// beside it (a string pointer and a type name or list of names), so the
    /// node reads as that type; a map that merely has such keys (properties
    /// named `$ref` and `type`, enum data) is kept.
    private static func typedReferencesRead(_ schema: MLXLMCommon.JSONValue, depth: Int) -> MLXLMCommon.JSONValue {
        guard depth < 64 else { return schema }
        switch schema {
        case .object(var object):
            if case .string? = object["$ref"], isTypeName(object["type"]) { object.removeValue(forKey: "$ref") }
            return .object(object.mapValues { typedReferencesRead($0, depth: depth + 1) })
        case .array(let items):
            return .array(items.map { typedReferencesRead($0, depth: depth + 1) })
        default:
            return schema
        }
    }

    private static func isTypeName(_ value: MLXLMCommon.JSONValue?) -> Bool {
        switch value {
        case .string?: true
        case .array(let names)?: !names.isEmpty && names.allSatisfy { if case .string = $0 { true } else { false } }
        default: false
        }
    }

    /// How many of `calls` break the declaration when the request returns
    /// them as generated; a request that validates its calls breaks none.
    static func countBreakingDeclaration(
        _ calls: [ToolCall], prepared: ToolChoicePromptPolicy.Prepared, responseStarted: Bool
    ) -> Int {
        guard prepared.returnsAutoCallsAsGenerated(afterResponseStarted: responseStarted) else { return 0 }
        return calls.filter { breaksDeclaration($0, prepared: prepared) }.count
    }

    /// Calls withheld until the end of generation. When the token limit cut
    /// the answer (`cutAtLimit`, `TokenLimitCutPolicy`), a set that fails is
    /// checked one call at a time and a call that fails is dropped: forced
    /// choices hold every call to its schema, as always, and for `auto` only
    /// the last, which the limit may have cut, is held to the declarations
    /// without `strict` (`truncated`). A forced choice left with none ends
    /// `length`. A call under `tool_choice: none` is the model's and still
    /// refused, as would be more calls than `parallel_tool_calls: false`
    /// allows (`ParallelToolCallPolicy` already kept only the first). Returns
    /// how many calls it dropped.
    @discardableResult
    static func validateWithheld(
        _ calls: inout [ToolCall],
        prepared: ToolChoicePromptPolicy.Prepared,
        truncated: Bool = false,
        cutAtLimit: Bool,
        responseStarted: Bool = false
    ) throws -> Int {
        do {
            try validate(calls, prepared: prepared, truncated: truncated, responseStarted: responseStarted)
            return 0
        } catch {
            guard cutAtLimit, prepared.allowsParallelCalls || calls.count <= 1,
                prepared.mode != .none || calls.isEmpty
            else { throw error }
            let held = calls
            calls = held.indices.filter { index in
                (try? validate([held[index]], prepared: prepared, truncated: truncated && index == held.count - 1,
                    responseStarted: responseStarted)) != nil
            }.map { held[$0] }
            return held.count - calls.count
        }
    }

    /// Reserved-metadata forgery guard for untrusted payloads. The
    /// `originalBooleanSchemaKey` marker is injected by our own normalizer, so
    /// a client that sends it is forging internal state.
    ///
    /// This is deliberately NOT a grammar-feasibility check: `auto` never
    /// compiles an inference grammar (`ToolConstraintFactory.make` returns nil
    /// for `.auto`), so every JSON-Schema construct `validateJSONSchema`
    /// understands — unions, `$ref`/`$defs`, `pattern`, `if`/`then` — stays
    /// admissible. Coordinator-fed bodies arrive already normalized and
    /// legitimately carry the marker, hence the opt-out.
    static func rejectReservedSchemaMetadata(
        _ tools: [OpenAITool]?,
        allowInternalSchemaMetadata: Bool = true
    ) throws {
        guard !allowInternalSchemaMetadata else { return }
        for tool in tools ?? [] {
            guard let parameters = tool.function.parameters else { continue }
            switch scanReservedSchemaMetadata(parameters, depth: 0) {
            case .clean:
                continue
            case .marker:
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "tool schema contains reserved internal metadata", refusal: .reservedToolSchemaMetadata)
            case .beyondWalkBound:
                throw MultiModelBatchSchedulerEngineError.invalidToolPayload(
                    "tool schema exceeds the reserved-metadata scan depth", refusal: .reservedToolSchemaMetadata)
            }
        }
    }

    private enum ReservedMetadataScan {
        case clean
        case marker
        case beyondWalkBound
    }

    /// Schema-position walk: only nodes that ARE schemas are inspected. A map
    /// whose *keys* are user-chosen names — `properties`, `patternProperties`,
    /// `definitions`, `$defs` — is descended through its values, never treated
    /// as a schema itself, so a tool that legitimately declares a property
    /// named after the marker is not mistaken for a forgery.
    ///
    /// Fail-closed walk bound: the normalizer's marker-folding walk
    /// (`constantMarkedCombinator`) is depth-unbounded, so a guard that
    /// silently stopped scanning below its own horizon could vouch for a
    /// schema whose forged marker later folds upward into a shallow position
    /// downstream consumers trust. A schema too deep to scan cannot be
    /// vouched marker-free, so a container beyond `maxMetadataWalkDepth`
    /// rejects instead of passing unscanned; scalars cannot carry the marker
    /// and stay clean at any depth.
    private static func scanReservedSchemaMetadata(
        _ schema: ToolArgumentJSONValue,
        depth: Int
    ) -> ReservedMetadataScan {
        switch schema {
        case .array(let values):
            guard depth <= maxMetadataWalkDepth else { return .beyondWalkBound }
            for child in values {
                let scan = scanReservedSchemaMetadata(child, depth: depth + 1)
                if scan != .clean { return scan }
            }
            return .clean
        case .object(let object):
            guard depth <= maxMetadataWalkDepth else { return .beyondWalkBound }
            if object[ToolSchemaNormalization.originalBooleanSchemaKey] != nil {
                return .marker
            }
            for key in [
                "additionalProperties", "additionalItems", "contains",
                "contentSchema", "if", "then", "else", "not", "propertyNames",
                "unevaluatedItems", "unevaluatedProperties", "items",
                "allOf", "anyOf", "oneOf", "prefixItems",
            ] {
                if let child = object[key] {
                    let scan = scanReservedSchemaMetadata(
                        child, depth: depth + 1)
                    if scan != .clean { return scan }
                }
            }
            for key in [
                "properties", "patternProperties", "dependentSchemas",
                "dependencies", "definitions", "$defs",
            ] {
                if case .object(let children)? = object[key] {
                    for child in children.values {
                        let scan = scanReservedSchemaMetadata(
                            child, depth: depth + 1)
                        if scan != .clean { return scan }
                    }
                }
            }
            return .clean
        default:
            return .clean
        }
    }

    private static func violation(
        _ message: String
    ) -> MultiModelBatchSchedulerEngineError {
        .toolChoiceViolation(message)
    }

    /// Response-format post-validation over the same compiled subset.
    static func satisfies(_ value: MLXLMCommon.JSONValue, schema: ToolValueSchema,
                          propertyNames: ToolConstraintSchemaCompiler.PropertyNames = .response) -> Bool {
        validate(value, against: schema, exactKeys: propertyNames == .json)
    }

    /// Response-format post-validation against a caller's JSON Schema that the
    /// compiled subset does not cover, with the broad validator `auto` tool
    /// calls use.
    static func satisfies(_ value: MLXLMCommon.JSONValue, jsonSchema: MLXLMCommon.JSONValue) -> Bool {
        validateJSONSchema(value, schema: jsonSchema, depth: 0)
    }

    private static func validate(
        _ value: ToolArgumentJSONValue,
        against schema: ToolValueSchema,
        exactKeys: Bool = false
    ) -> Bool {
        if value == .null { return schema.nullable }
        switch (schema, value) {
        case (.object(let properties, let allowsAdditional, _), .object(let object)):
            let byName = Dictionary(
                uniqueKeysWithValues: properties.map { ($0.name, $0) })
            var missing = properties.count(where: \.required)
            for (name, value) in object {
                guard let property = byName[name], !exactKeys || property.name.utf8.elementsEqual(name.utf8) else {
                    if !allowsAdditional { return false }
                    continue
                }
                if property.required { missing -= 1 }
                if !validate(value, against: property.schema, exactKeys: exactKeys) { return false }
            }
            return missing == 0
        case (
            .array(let items, let minItems, let maxItems, _),
            .array(let values)
        ):
            guard values.count >= minItems,
                maxItems.map({ values.count <= $0 }) ?? true
            else { return false }
            return values.allSatisfy { validate($0, against: items, exactKeys: exactKeys) }
        case (.string(let allowed, _), .string(let value)):
            return allowed?.contains(value) ?? true
        case (.formatted(let format, _), .string(let value)):
            return formatAssertionSatisfied(value, format: format.rawValue) ?? true
        case (.boundedInteger(let minimum, let maximum, _), .int(let value)):
            return (minimum.map { value >= $0 } ?? true) && (maximum.map { value <= $0 } ?? true)
        case (.boundedInteger(let minimum, let maximum, _), .double(let value)):
            guard value.isFinite, abs(value) < exactDoubleIntegerLimit, let integer = Int(exactly: value) else { return false }
            return (minimum.map { integer >= $0 } ?? true) && (maximum.map { integer <= $0 } ?? true)
        case (.boolean(let allowed, _), .bool(let value)):
            return allowed?.contains(value) ?? true
        case (.integer(let allowed, _), .int(let value)):
            return allowed?.contains(value) ?? true
        case (.integer(let allowed, _), .double(let value)):
            guard value.isFinite,
                abs(value) < exactDoubleIntegerLimit,
                let integer = Int(exactly: value)
            else { return false }
            return allowed?.contains(integer) ?? true
        case (.number(let allowed, _), .int(let value)):
            return allowed?.contains(Double(value)) ?? true
        case (.number(let allowed, _), .double(let value)):
            return value.isFinite && (allowed?.contains(value) ?? true)
        case (.null, .null):
            return true
        default:
            return false
        }
    }

    /// `DARKBLOOM_TOOL_SCHEMA_TRISTATE`: the broad check (`validateJSONSchema`)
    /// gives each assertion a verdict of pass, fail or undecided, and only a
    /// decisive fail refuses. An assertion it cannot decide is undecided: a
    /// non-literal `pattern`, a `format` it does not assert (unknown, or
    /// `DARKBLOOM_TOOL_ARGUMENT_FORMATS` off), a `$ref` it could not inline, a
    /// keyword it does not evaluate (`dependencies`, `unevaluatedItems`,
    /// `unevaluatedProperties`), a schema past the depth bound. Undecided
    /// propagates: `not` of it is undecided, `oneOf` counts only decisive
    /// passes and is undecided while an undecided branch could change the
    /// count, `if` that is undecided passes only when `then` and `else` both
    /// pass and fails only when both fail, and `anyOf`, `contains` and
    /// `patternProperties` likewise. Local `$ref`s are inlined first
    /// (`QwenStrictToolSchema.inlineReferences`; a schema it refuses is checked
    /// as written, its references undecided). Before, an undecided assertion
    /// read as satisfied, so `not`, `oneOf` and `if` refused values OpenRouter's
    /// validator accepts (TESTAUDIT D7-S1: a Pydantic `oneOf` of `$ref`s
    /// refused every value). Off (`0`, `false`, `no`, `off`): today's verdicts,
    /// with no inlining. On by default; read once per process; the LaunchAgent
    /// forwards it; tests set `schemaTriState`.
    static let triStateEnvironmentKey = "DARKBLOOM_TOOL_SCHEMA_TRISTATE"
    @TaskLocal static var schemaTriState = triStateEnabled(ProcessInfo.processInfo.environment)

    static func triStateEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[triStateEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// The broad check's verdict on a value: only `fail` refuses.
    enum SchemaVerdict: Sendable, Equatable {
        case pass, fail, undecided
    }

    /// The broad check's verdict (`schemaTriState` as set), local `$ref`s
    /// inlined when on; its pattern checks share `patternSteps`.
    static func jsonSchemaVerdict(
        _ value: MLXLMCommon.JSONValue, jsonSchema: MLXLMCommon.JSONValue,
        patternSteps budget: Int = maxVerdictPatternSteps
    ) -> SchemaVerdict {
        let triState = schemaTriState
        var patternSteps = budget
        return evaluateJSONSchema(value, schema: triState ? inlinedForCheck(jsonSchema) : jsonSchema,
            depth: 0, triState: triState, patternSteps: &patternSteps)
    }

    /// `schema` with its local `$ref`s inlined; as written when the inliner
    /// refuses it (a cycle, a non-local pointer, a constrained reference, its
    /// bounds), so those references stay undecided. Unlike `inlined`, a type
    /// beside a reference is never read as the reference's assertion.
    private static func inlinedForCheck(_ schema: ToolArgumentJSONValue) -> ToolArgumentJSONValue {
        var budget = QwenStrictToolSchema.maximumInlinedNodes
        return (try? QwenStrictToolSchema.inlineReferences(schema, budget: &budget)) ?? schema
    }

    /// Broader validation path for unconstrained `auto`. Required/named use
    /// the smaller grammar subset above; auto remains model-selected but its
    /// parsed call must still satisfy common JSON-Schema assertions.
    private static func validateJSONSchema(
        _ value: ToolArgumentJSONValue,
        schema: ToolArgumentJSONValue,
        depth: Int
    ) -> Bool {
        jsonSchemaVerdict(value, jsonSchema: schema) != .fail
    }

    /// A nested resource changes the base for pointers. It inherits the
    /// enclosing dialect until it declares one of its own.
    private struct InklingResource {
        let root: ToolArgumentJSONValue
        let replacesReference: Bool

        init(_ root: ToolArgumentJSONValue, inheriting parent: InklingResource? = nil) {
            self.root = root
            guard case .object(let fields) = root, let declaration = fields["$schema"] else {
                replacesReference = parent?.replacesReference ?? true
                return
            }
            guard case .string(let dialect) = declaration else {
                replacesReference = false
                return
            }
            replacesReference = ["draft-06", "draft-07"].contains { draft in
                let path = "json-schema.org/\(draft)/schema"
                return ["http://", "https://"].contains { prefix in
                    dialect == prefix + path || dialect == prefix + path + "#"
                }
            }
        }

        func entering(_ schema: ToolArgumentJSONValue) -> Self {
            guard case .object(let object) = schema else { return self }
            for key in ["$id", "id"] {
                if case .string(let id)? = object[key], !id.isEmpty && !id.hasPrefix("#") {
                    return Self(schema, inheriting: self)
                }
            }
            return self
        }
    }

    /// A single call shares this allowance across all local references,
    /// including recursive references and unions. No remote lookup.
    private final class InklingReferenceWork {
        var remaining = QwenStrictToolSchema.maximumInlinedNodes
        var incomplete = false
        let authored: Bool

        init(authored: Bool) { self.authored = authored }

        func cannotResolve() { incomplete = true }

        func consume(_ count: Int = 1) -> Bool {
            guard remaining >= count else { cannotResolve(); return false }
            remaining -= count
            return true
        }

        /// Follow replacement references and aliases without asserting siblings
        /// in place. Match the sampler's 32-hop bound, including on cycles.
        /// Each hop still spends one pointer lookup and one schema visit.
        func followingAliases(_ schema: ToolArgumentJSONValue, in resource: InklingResource)
            -> (node: ToolArgumentJSONValue, scope: InklingResource)? {
            var node = schema
            var scope = resource.entering(node)
            var hops = 0
            while case .object(let fields) = node, case .string(let pointer)? = fields["$ref"] {
                guard scope.replacesReference || fields.keys.allSatisfy({
                    $0 == "$ref" || $0 == "$defs" || $0 == "definitions"
                        // On a rendered reference the evaluator already ignores this type.
                        || (!authored && $0 == "type")
                        || ToolConstraintValidation.renderOnlyAnnotationKeys.contains($0)
                }) else { break }
                guard hops < 32, let next = target(pointer, in: scope), consume() else { return nil }
                node = next.node
                scope = next.scope
                hops += 1
            }
            return (node, scope)
        }

        func target(_ pointer: String, in resource: InklingResource)
            -> (node: ToolArgumentJSONValue, scope: InklingResource)? {
            guard pointer.utf8.count <= 1024, consume() else { return nil }
            if pointer == "#" {
                guard QwenStrictToolSchema.isInklingSchema(resource.root) else { return nil }
                return (resource.root, resource)
            }
            guard let parts = QwenStrictToolSchema.inklingPointerParts(pointer), parts.count <= 32 else { return nil }
            var node = resource.root
            var scope = resource
            var inSchemaMap = false
            for part in parts {
                guard let key = QwenStrictToolSchema.decodeInklingToken(part) else { return nil }
                switch node {
                case .object(let fields):
                    guard let index = fields.index(forKey: key),
                          fields[index].key.utf8.elementsEqual(key.utf8) else { return nil }
                    node = fields[index].value
                    // A map of named schemas is not itself a schema.
                    inSchemaMap = !inSchemaMap && ["$defs", "definitions", "properties", "patternProperties",
                        "dependentSchemas", "dependencies"].contains(key)
                case .array(let items):
                    inSchemaMap = false
                    guard let index = Int(key), String(index) == key, items.indices.contains(index) else { return nil }
                    node = items[index]
                default: return nil
                }
                if !inSchemaMap { scope = scope.entering(node) }
            }
            // Returning nil follows the same incomplete-verdict path as a
            // missing token, both for aliases and references with siblings.
            guard QwenStrictToolSchema.isInklingSchema(node) else { return nil }
            return (node, scope)
        }
    }

    /// `validateJSONSchema`'s evaluation. `triState` off: what this check
    /// cannot decide reads as satisfied (the earlier two-valued verdicts).
    private static func evaluateJSONSchema(
        _ value: ToolArgumentJSONValue,
        schema input: ToolArgumentJSONValue,
        depth: Int,
        triState: Bool,
        resource: InklingResource? = nil,
        work: InklingReferenceWork? = nil,
        patternSteps: inout Int
    ) -> SchemaVerdict {
        if let work, !work.consume() { return .undecided }
        // Only structural descent and references with sibling assertions
        // need another evaluation frame on the cooperative thread.
        guard depth <= (work == nil ? 32 : 12) else {
            work?.cannotResolve()
            return triState ? .undecided : .fail
        }
        let schema: ToolArgumentJSONValue
        let scope: InklingResource?
        if let work, let resource {
            guard let resolved = work.followingAliases(input, in: resource) else {
                work.cannotResolve()
                return .undecided
            }
            schema = resolved.node
            scope = resolved.scope
        } else {
            schema = input
            scope = nil
        }
        if case .bool(let accepts) = schema { return accepts ? .pass : .fail }
        guard case .object(let object) = schema else { return triState ? .undecided : .fail }
        if object["type"] == .string("string"),
            case .bool(let accepts)? =
                object[ToolSchemaNormalization.originalBooleanSchemaKey],
            object.keys.allSatisfy({
                $0 == "type"
                    || $0 == ToolSchemaNormalization.originalBooleanSchemaKey
                    || renderOnlyAnnotationKeys.contains($0)
            })
        {
            return accepts ? .pass : .fail
        }

        // Set by an assertion this check cannot decide (tri-state only).
        var undecided = false
        func sub(_ child: ToolArgumentJSONValue, _ childSchema: ToolArgumentJSONValue) -> SchemaVerdict {
            evaluateJSONSchema(child, schema: childSchema, depth: depth + 1, triState: triState,
                resource: scope, work: work, patternSteps: &patternSteps)
        }
        /// False on a decisive fail; an undecided verdict is noted.
        func holds(_ verdict: SchemaVerdict) -> Bool {
            switch verdict {
            case .pass: return true
            case .undecided: undecided = true; return true
            case .fail: return false
            }
        }
        func finish() -> SchemaVerdict { undecided ? .undecided : .pass }

        // Outside the Inkling opt-in this validator does not resolve references, so the `$ref`/
        // `$dynamicRef`/`$recursiveRef` assertion itself is not-asserted
        // (tri-state: undecided; local `$ref`s were inlined before).
        // Sibling assertions are conjunctive with the reference (draft
        // 2019-09+), so everything the AUTHOR wrote beside it — const, enum,
        // combinators, bounds, properties — is still enforced below; skipping
        // them would let a schema-violating call through merely because a
        // reference sat beside the constraint. The one exception is the
        // sibling `type`: the normalizer injects a render type onto typeless
        // nodes (a bare `{"$ref":…}` becomes `type:"string"` even when the
        // referenced schema is an object), so on a ref-bearing node `type`
        // cannot be attributed to the author and is not enforced on legacy
        // paths or when Inkling has only the rendered declarations.
        let refBearing = object["$ref"] != nil || object["$dynamicRef"] != nil
            || object["$recursiveRef"] != nil
        var unresolved = refBearing
        if let work, let scope, case .string(let pointer)? = object["$ref"],
           let target = work.target(pointer, in: scope) {
            let resolved = evaluateJSONSchema(value, schema: target.node, depth: depth + 1,
                triState: triState, resource: target.scope, work: work, patternSteps: &patternSteps)
            if !holds(resolved) { return .fail }
            unresolved = object["$dynamicRef"] != nil || object["$recursiveRef"] != nil
        }
        // An unevaluated reference must not approve a call. A separate
        // passing anyOf branch can still establish a definite verdict.
        if unresolved { work?.cannotResolve() }
        if triState, unresolved || (work == nil && object["dependencies"] != nil) || object["unevaluatedItems"] != nil
            || object["unevaluatedProperties"] != nil
        {
            undecided = true
        }

        // Finite-value identity subsumes typing: a typeless `{"enum":["a",1]}`
        // gets render type "string" injected from its first member, yet 1 is
        // still a schema-valid emission. A matched `const`/`enum` therefore
        // suppresses the sibling `type` assertion below.
        var finiteMatched = false
        if let constant = object["const"] {
            guard jsonSchemaEqual(value, constant) else { return .fail }
            finiteMatched = true
        }
        if case .array(let values)? = object["enum"] {
            if let work {
                var found = false
                for option in values {
                    guard work.consume() else { return .undecided }
                    if jsonSchemaEqual(value, option) { found = true; break }
                }
                guard found else { return .fail }
            } else if !values.contains(where: { jsonSchemaEqual(value, $0) }) {
                return .fail
            }
            finiteMatched = true
        }
        if case .array(let variants)? = object["allOf"] {
            for variant in variants where !holds(sub(value, variant)) { return .fail }
        }
        // A satisfied non-empty `anyOf`/`oneOf` already enforced each
        // branch's own `type` assertion. The sibling `type` on such nodes is
        // (in every coordinator-normalized body) the render type injected
        // from the FIRST branch; enforcing it conjunctively would veto every
        // schema-valid emission from the other branches. `allOf` is NOT
        // exempted: its branches are conjunctive, so a type derived from
        // branch one is implied by the conjunction anyway.
        var unionAsserted = false
        if case .array(let variants)? = object["anyOf"] {
            let incompleteBefore = work?.incomplete
            var passed = false
            var open = false
            for variant in variants {
                let verdict = sub(value, variant)
                if verdict == .pass { passed = true; break }
                if verdict == .undecided { open = true }
            }
            guard passed || open else { return .fail }
            if !passed {
                undecided = true
            } else if let incompleteBefore {
                // A decisive match settles this union. Keep earlier failures
                // to resolve other assertions and never refund spent work.
                work?.incomplete = incompleteBefore
            }
            unionAsserted = true
        }
        if case .array(let variants)? = object["oneOf"] {
            // Only decisive passes count; undecided while an undecided branch
            // could still make the count other than one.
            var passes = 0
            var open = 0
            for variant in variants {
                switch sub(value, variant) {
                case .pass: passes += 1
                case .undecided: open += 1
                case .fail: break
                }
                if passes > 1 { return .fail }
            }
            if passes == 0 && open == 0 { return .fail }
            if !(passes == 1 && open == 0) { undecided = true }
            unionAsserted = true
        }
        if let negated = object["not"] {
            switch sub(value, negated) {
            case .pass: return .fail
            case .undecided: undecided = true
            case .fail: break
            }
        }
        // `if`/`then`/`else` are fully decidable from the instance alone, so
        // the auto path enforces them. `unevaluatedItems`/
        // `unevaluatedProperties`/`contentSchema` need annotation tracking
        // this validator does not do and stay not-asserted.
        if let condition = object["if"] {
            switch sub(value, condition) {
            case .pass:
                if let consequent = object["then"], !holds(sub(value, consequent)) { return .fail }
            case .fail:
                if let alternative = object["else"], !holds(sub(value, alternative)) { return .fail }
            case .undecided:
                // Either branch may apply: both fail refuses, both pass holds.
                let consequent = object["then"].map { sub(value, $0) } ?? .pass
                let alternative = object["else"].map { sub(value, $0) } ?? .pass
                if consequent == .fail && alternative == .fail { return .fail }
                if !(consequent == .pass && alternative == .pass) { undecided = true }
            }
        }

        if value == .null,
            (object["nullable"] == .bool(true) && !draft7Nullable)
                || object[ToolConstraintSchemaCompiler.nullUnionMarker] == .bool(true)
                || schemaTypes(object["type"]).contains("null")
        {
            return finish()
        }
        // A render type the ingress repair wrote beside a mixed `enum`, a `not`
        // of that type or an `if`/`then`/`else` typed otherwise (and beside a
        // union) does not hold a non-null value the node admits, as the call
        // parser reads it (`QwenParserLiteralReading.rendersSiblingType`, the
        // SDK's `ToolArgumentNormalization.rendersSiblingType`).
        let renderHint = value != .null && QwenParserLiteralReading.rendersSiblingType(object)
        // An authored type restricts a finite choice or a union. Keep the
        // existing repair heuristic for render hints on every other path.
        if work?.authored == true || (!unionAsserted && !finiteMatched && !refBearing && !renderHint) {
            let types = schemaTypes(object["type"])
            if !types.isEmpty,
                !types.contains(where: { matches(value, type: $0) })
            {
                return .fail
            }
        }

        switch value {
        case .object(let values):
            // Property names compare by Unicode scalar sequence: Swift
            // dictionary lookup uses canonical equivalence, but JSON Schema
            // treats a precomposed declared "é" and a generated decomposed
            // "e\u{301}" key as DISTINCT names — the latter is an additional
            // property and does not satisfy `required`.
            let presentKeys = Set(values.keys.map(unicodeScalarIdentity))
            if case .array(let required)? = object["required"] {
                for member in required {
                    guard case .string(let name) = member,
                        presentKeys.contains(unicodeScalarIdentity(name))
                    else {
                        return .fail
                    }
                }
            }
            // In Draft 7 a dependency is a list of required property names
            // or a schema applied to the whole object when its trigger exists.
            if let work, case .object(let rules)? = object["dependencies"] {
                guard work.consume(rules.count) else { return .undecided }
                for (trigger, rule) in rules where presentKeys.contains(unicodeScalarIdentity(trigger)) {
                    if case .array(let names) = rule {
                        guard work.consume(names.count) else { return .undecided }
                        for entry in names {
                            guard case .string(let name) = entry,
                                  presentKeys.contains(unicodeScalarIdentity(name)) else { return .fail }
                        }
                    } else if !holds(sub(value, rule)) {
                        return .fail
                    }
                }
            }
            // `dependentRequired`, `dependentSchemas`, and `propertyNames`
            // are fully decidable from the instance alone, so the auto path
            // enforces them. A `dependentRequired` entry whose value is not
            // an array, or a listed name that is not a string, is not an
            // intelligible constraint and is not-asserted (skipped), never a
            // rejection.
            if case .object(let dependents)? = object["dependentRequired"] {
                for (trigger, names) in dependents
                where presentKeys.contains(unicodeScalarIdentity(trigger)) {
                    guard case .array(let required) = names else { continue }
                    for member in required {
                        guard case .string(let name) = member else { continue }
                        if !presentKeys.contains(unicodeScalarIdentity(name)) {
                            return .fail
                        }
                    }
                }
            }
            if case .object(let dependents)? = object["dependentSchemas"] {
                for (trigger, subschema) in dependents
                where presentKeys.contains(unicodeScalarIdentity(trigger)) {
                    if !holds(sub(.object(values), subschema)) { return .fail }
                }
            }
            if let names = object["propertyNames"] {
                for key in values.keys where !holds(sub(.string(key), names)) { return .fail }
            }
            let properties: [String: ToolArgumentJSONValue]
            if case .object(let raw)? = object["properties"] {
                properties = raw
            } else {
                properties = [:]
            }
            let declared: [[UInt32]: ToolArgumentJSONValue] = Dictionary(
                properties.map { (unicodeScalarIdentity($0.key), $0.value) },
                uniquingKeysWith: { first, _ in first })
            let patterns: [String: ToolArgumentJSONValue]
            if case .object(let raw)? = object["patternProperties"] {
                patterns = raw
            } else {
                patterns = [:]
            }
            // INVARIANT: an assertion this validator declines to evaluate is
            // never allowed to fail a schema-valid tool call. `auto` has no
            // pre-flight feasibility gate, so an unevaluatable
            // `patternProperties` entry goes UNENFORCED — and so does the
            // `additionalProperties` fallback for that property, which would
            // otherwise reject a name that might have matched the pattern we
            // could not decide. Tri-state: either leaves the object undecided
            // when it would refuse the property.
            let enforcePatterns = patterns.count <= maxSafePatternCount
            if triState, !enforcePatterns, !patterns.isEmpty { undecided = true }
            for (name, child) in values {
                let nameIdentity = unicodeScalarIdentity(name)
                if let schema = declared[nameIdentity], !holds(sub(child, schema)) {
                    return .fail
                }
                var matching: [ToolArgumentJSONValue] = []
                var possible: [ToolArgumentJSONValue] = []
                var patternUnknown = !enforcePatterns
                if enforcePatterns {
                    for (pattern, patternSchema) in patterns {
                        guard let matched = patternAssertionSatisfied(
                            name, pattern: pattern, patternSteps: &patternSteps)
                        else {
                            patternUnknown = true
                            possible.append(patternSchema)
                            continue
                        }
                        if matched { matching.append(patternSchema) }
                    }
                }
                for patternSchema in matching where !holds(sub(child, patternSchema)) {
                    return .fail
                }
                if triState {
                    for patternSchema in possible where sub(child, patternSchema) != .pass {
                        undecided = true
                    }
                }
                if declared[nameIdentity] == nil, matching.isEmpty,
                    let additional = object["additionalProperties"]
                {
                    if !patternUnknown {
                        if !holds(sub(child, additional)) { return .fail }
                    } else if triState, sub(child, additional) != .pass {
                        undecided = true
                    }
                }
            }
            return countWithinBounds(
                values.count, minimum: object["minProperties"],
                maximum: object["maxProperties"]) ? finish() : .fail

        case .array(let values):
            if !countWithinBounds(
                values.count, minimum: object["minItems"],
                maximum: object["maxItems"])
            {
                return .fail
            }
            let prefix: [ToolArgumentJSONValue]
            if case .array(let schemas)? = object["prefixItems"] {
                prefix = schemas
            } else {
                prefix = []
            }
            let legacyTuple: [ToolArgumentJSONValue]?
            if prefix.isEmpty, case .array(let schemas)? = object["items"] {
                legacyTuple = schemas
            } else {
                legacyTuple = nil
            }
            for (index, child) in values.enumerated() {
                let childSchema: ToolArgumentJSONValue?
                if index < prefix.count {
                    childSchema = prefix[index]
                } else if let legacyTuple {
                    childSchema = index < legacyTuple.count
                        ? legacyTuple[index]
                        : object["additionalItems"]
                } else if let items = object["items"] {
                    childSchema = items
                } else {
                    childSchema = nil
                }
                if let childSchema, !holds(sub(child, childSchema)) {
                    return .fail
                }
            }
            if object["uniqueItems"] == .bool(true),
                Set(values.map(jsonSchemaIdentity)).count != values.count
            {
                return .fail
            }
            if let contains = object["contains"] {
                var minimum = 1
                if let raw = object["minContains"] {
                    guard let value = countBound(raw), value >= 0 else { return .fail }
                    minimum = value
                }
                var maximum: Int?
                if let raw = object["maxContains"] {
                    guard let value = countBound(raw), value >= 0 else { return .fail }
                    maximum = value
                }
                // Decisive matches, and items that may match.
                var matched = 0
                var open = 0
                for child in values {
                    switch sub(child, contains) {
                    case .pass: matched += 1
                    case .undecided: open += 1
                    case .fail: break
                    }
                }
                if matched + open < minimum || maximum.map({ matched > $0 }) == true {
                    return .fail
                }
                if matched < minimum || maximum.map({ matched + open > $0 }) == true {
                    undecided = true
                }
            }
            return finish()

        case .string(let string):
            if !countWithinBounds(
                string.unicodeScalars.count, minimum: object["minLength"],
                maximum: object["maxLength"])
            {
                return .fail
            }
            if case .string(let pattern)? = object["pattern"] {
                switch patternAssertionSatisfied(string, pattern: pattern, patternSteps: &patternSteps) {
                case false?: return .fail
                case nil: if triState { undecided = true }
                case true?: break
                }
            }
            if case .string(let format)? = object["format"] {
                if checksFormats {
                    switch formatAssertionSatisfied(string, format: format) {
                    case false?: return .fail
                    case nil: if triState { undecided = true }
                    case true?: break
                    }
                } else if triState {
                    undecided = true
                }
            }
            return finish()

        case .int:
            return validateNumber(value, object: object) ? finish() : .fail
        case .double(let number):
            return number.isFinite && validateNumber(value, object: object) ? finish() : .fail
        case .null, .bool:
            return finish()
        }
    }

    /// Tri-state format assertion, as `patternAssertionSatisfied`: the verdict
    /// of OpenRouter's validator (`@cfworker/json-schema` `format.ts`, ported
    /// exactly in `CfworkerFormat`); `nil` (not asserted) for a format outside
    /// its table, `regex`, or a value over `formatInputLimit`.
    static func formatAssertionSatisfied(_ value: String, format: String) -> Bool? {
        guard value.utf8.count <= formatInputLimit else { return nil }
        return CfworkerFormat.satisfied(value, format: format)
    }

    /// Tri-state pattern assertion: `true` = the value matches, `false` = the
    /// value decisively does not match, `nil` = the assertion CANNOT be
    /// evaluated here and is therefore NOT ASSERTED. Only a decisive `false`
    /// may reject — `auto` no longer pre-screens tool schemas for grammar
    /// feasibility, so a regex outside this subset must leave an otherwise
    /// schema-valid tool call intact.
    ///
    /// Linear-time subset for post-generation `auto` validation. Foundation's
    /// backtracking regex engine can spend unbounded CPU on user-controlled
    /// schemas. Literal contains/prefix/suffix/exact patterns are decided
    /// directly; any other pattern goes to `JSPatternRegex` (a backtracking-free
    /// JavaScript `u`-mode subset, as OpenRouter's validator reads `pattern`)
    /// when `DARKBLOOM_TOOL_PATTERN_REGEX` is on (opt-in). A pattern outside that
    /// subset, any non-literal pattern with the switch off, any oversized
    /// input, and a check past the verdict's `patternSteps` is undecided
    /// rather than failed.
    ///
    /// Comparison is by Unicode scalar sequence: Swift `String` equality and
    /// prefix/suffix/contains use canonical equivalence, but JSON Schema regex
    /// matching does not normalize, so a precomposed `^é$` must not match a
    /// generated decomposed `e\u{301}`.
    private static func patternAssertionSatisfied(
        _ value: String,
        pattern: String,
        patternSteps: inout Int
    ) -> Bool? {
        guard value.utf8.count <= maxSafePatternInputBytes else { return nil }
        guard let components = safePatternComponents(pattern) else {
            return JSPatternRegex.enabled ? JSPatternRegex.test(pattern, value, steps: &patternSteps) : nil
        }
        let candidate = unicodeScalarIdentity(value)
        let literal = unicodeScalarIdentity(components.literal)
        switch (components.anchoredStart, components.anchoredEnd) {
        case (true, true):
            return candidate == literal
        case (true, false):
            return candidate.starts(with: literal)
        case (false, true):
            return candidate.suffix(literal.count).elementsEqual(literal)
        case (false, false):
            return scalarSequenceContains(candidate, literal)
        }
    }

    /// Bounded naive substring search over Unicode scalars: the literal is at
    /// most 128 pattern bytes and the candidate at most 16 KiB, so the worst
    /// case stays small and allocation-free.
    private static func scalarSequenceContains(
        _ candidate: [UInt32],
        _ literal: [UInt32]
    ) -> Bool {
        guard !literal.isEmpty else { return true }
        guard candidate.count >= literal.count else { return false }
        for start in 0 ... (candidate.count - literal.count) {
            if candidate[start ..< start + literal.count].elementsEqual(literal) {
                return true
            }
        }
        return false
    }

    private static func safePatternComponents(
        _ pattern: String
    ) -> (anchoredStart: Bool, anchoredEnd: Bool, literal: String)? {
        guard pattern.utf8.count <= maxSafePatternBytes else { return nil }
        var literal = pattern[...]
        let anchoredStart = literal.first == "^"
        if anchoredStart { literal.removeFirst() }
        let anchoredEnd = literal.last == "$"
        if anchoredEnd { literal.removeLast() }
        let regexMetacharacters = CharacterSet(charactersIn: #"\\.^$|?*+()[]{}"#)
        guard literal.unicodeScalars.allSatisfy({
            !regexMetacharacters.contains($0)
        }) else { return nil }
        return (anchoredStart, anchoredEnd, String(literal))
    }

    private static func schemaTypes(
        _ raw: ToolArgumentJSONValue?
    ) -> Set<String> {
        switch raw {
        case .string(let type):
            [type.lowercased()]
        case .array(let values):
            Set(values.compactMap {
                if case .string(let type) = $0 { return type.lowercased() }
                return nil
            })
        default:
            []
        }
    }

    private static func matches(
        _ value: ToolArgumentJSONValue,
        type: String
    ) -> Bool {
        switch (type, value) {
        case ("null", .null), ("boolean", .bool), ("object", .object),
            ("array", .array), ("string", .string), ("integer", .int),
            ("number", .int), ("number", .double):
            true
        case ("integer", .double(let number)):
            number.isFinite && number.rounded() == number
        default:
            false
        }
    }

    private static func jsonSchemaEqual(
        _ lhs: ToolArgumentJSONValue,
        _ rhs: ToolArgumentJSONValue
    ) -> Bool {
        jsonSchemaIdentity(lhs) == jsonSchemaIdentity(rhs)
    }

    private static func jsonSchemaIdentity(
        _ value: ToolArgumentJSONValue
    ) -> JSONSchemaValueIdentity {
        switch value {
        case .null:
            return .null
        case .bool(let value):
            return .bool(value)
        case .string(let value):
            return .string(unicodeScalarIdentity(value))
        case .int(let value):
            return .integer(value)
        case .double(let value):
            if value.isFinite, let integer = Int(exactly: value) {
                return .integer(integer)
            }
            return .floating(value.bitPattern)
        case .array(let values):
            return .array(values.map(jsonSchemaIdentity))
        case .object(let object):
            let keys = object.keys.sorted {
                unicodeScalarIdentity($0).lexicographicallyPrecedes(
                    unicodeScalarIdentity($1))
            }
            return .object(keys.flatMap {
                [.string(unicodeScalarIdentity($0)), jsonSchemaIdentity(object[$0]!)]
            })
        }
    }

    private static func unicodeScalarIdentity(_ value: String) -> [UInt32] {
        value.unicodeScalars.map(\.value)
    }

    private static func countWithinBounds(
        _ count: Int,
        minimum: ToolArgumentJSONValue?,
        maximum: ToolArgumentJSONValue?
    ) -> Bool {
        if let minimum = countBound(minimum), count < minimum { return false }
        if let maximum = countBound(maximum), count > maximum { return false }
        return true
    }

    static let renderOnlyAnnotationKeys: Set<String> = [
        "$anchor", "$comment", "$id", "$schema", "default", "deprecated",
        "description", "examples", "readOnly", "title", "writeOnly",
    ]

    /// JSON Schema treats numbers with zero fractional part as integers, so
    /// count bounds like `minLength: 1.0` are valid and must be enforced —
    /// not silently ignored because they decode as `.double`.
    private static func countBound(_ raw: ToolArgumentJSONValue?) -> Int? {
        switch raw {
        case .int(let value)?:
            return value
        case .double(let value)? where value.isFinite:
            return Int(exactly: value)
        default:
            return nil
        }
    }

    private static func validateNumber(
        _ value: ToolArgumentJSONValue,
        object: [String: ToolArgumentJSONValue]
    ) -> Bool {
        guard compareNumbers(value, value) != nil else { return false }
        if let minimum = object["minimum"],
            let comparison = compareNumbers(value, minimum)
        {
            let exclusive = object["exclusiveMinimum"] == .bool(true)
            if exclusive
                ? comparison != .orderedDescending
                : comparison == .orderedAscending
            {
                return false
            }
        }
        if let maximum = object["maximum"],
            let comparison = compareNumbers(value, maximum)
        {
            let exclusive = object["exclusiveMaximum"] == .bool(true)
            if exclusive
                ? comparison != .orderedAscending
                : comparison == .orderedDescending
            {
                return false
            }
        }
        if let minimum = object["exclusiveMinimum"],
            let comparison = compareNumbers(value, minimum),
            comparison != .orderedDescending
        {
            return false
        }
        if let maximum = object["exclusiveMaximum"],
            let comparison = compareNumbers(value, maximum),
            comparison != .orderedAscending
        {
            return false
        }
        if let multiple = object["multipleOf"] {
            guard isMultiple(value, of: multiple) == true else { return false }
        }
        return true
    }

    private static func isMultiple(
        _ value: ToolArgumentJSONValue,
        of multiple: ToolArgumentJSONValue
    ) -> Bool? {
        guard let multipleNumber = number(multiple),
            multipleNumber.isFinite,
            multipleNumber > 0,
            let valueDecimal = jsonDecimalMagnitude(value),
            let multipleDecimal = jsonDecimalMagnitude(multiple),
            multipleDecimal.coefficient > 0
        else {
            return nil
        }
        if valueDecimal.coefficient == 0 { return true }
        return decimalRatioIsInteger(valueDecimal, multipleDecimal)
    }

    private struct JSONDecimalMagnitude {
        var coefficient: UInt64
        var exponent: Int
    }

    /// Swift's JSON number representation keeps integers exact and stores
    /// non-integers as Double. A Double's shortest round-tripping String is its
    /// canonical decoded JSON decimal value, so divisibility can be checked as
    /// coefficient × 10^exponent without binary floating-point tolerance.
    private static func jsonDecimalMagnitude(
        _ value: ToolArgumentJSONValue
    ) -> JSONDecimalMagnitude? {
        switch value {
        case .int(let value):
            var coefficient = UInt64(value.magnitude)
            var exponent = 0
            while coefficient > 0, coefficient.isMultiple(of: 10) {
                coefficient /= 10
                exponent += 1
            }
            return .init(coefficient: coefficient, exponent: exponent)
        case .double(let value):
            guard value.isFinite else { return nil }
            return parseJSONDecimalMagnitude(String(abs(value)))
        default:
            return nil
        }
    }

    private static func parseJSONDecimalMagnitude(
        _ decimal: String
    ) -> JSONDecimalMagnitude? {
        let parts = decimal.lowercased().split(
            separator: "e",
            maxSplits: 1,
            omittingEmptySubsequences: false)
        guard let mantissa = parts.first else { return nil }
        let explicitExponent =
            parts.count == 2 ? Int(parts[1]) : 0
        guard let explicitExponent else { return nil }
        let mantissaParts = mantissa.split(
            separator: ".",
            maxSplits: 1,
            omittingEmptySubsequences: false)
        let fractionalDigits = mantissaParts.count == 2
            ? mantissaParts[1].count
            : 0
        let digits = mantissaParts.joined()
        guard var coefficient = UInt64(digits) else { return nil }
        var exponent = explicitExponent - fractionalDigits
        while coefficient > 0, coefficient.isMultiple(of: 10) {
            coefficient /= 10
            exponent += 1
        }
        return .init(coefficient: coefficient, exponent: exponent)
    }

    private static func decimalRatioIsInteger(
        _ numerator: JSONDecimalMagnitude,
        _ denominator: JSONDecimalMagnitude
    ) -> Bool {
        let common = greatestCommonDivisor(
            numerator.coefficient,
            denominator.coefficient)
        var reducedNumerator = numerator.coefficient / common
        var reducedDenominator = denominator.coefficient / common
        let exponentDifference = numerator.exponent - denominator.exponent

        if exponentDifference >= 0 {
            for _ in 0 ..< exponentDifference
            where reducedDenominator.isMultiple(of: 2) {
                reducedDenominator /= 2
            }
            for _ in 0 ..< exponentDifference
            where reducedDenominator.isMultiple(of: 5) {
                reducedDenominator /= 5
            }
            return reducedDenominator == 1
        }

        guard reducedDenominator == 1 else { return false }
        let requiredPower = -exponentDifference
        var twos = 0
        while reducedNumerator > 0, reducedNumerator.isMultiple(of: 2) {
            reducedNumerator /= 2
            twos += 1
        }
        var fives = 0
        while reducedNumerator > 0, reducedNumerator.isMultiple(of: 5) {
            reducedNumerator /= 5
            fives += 1
        }
        return twos >= requiredPower && fives >= requiredPower
    }

    private static func greatestCommonDivisor(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        var lhs = lhs
        var rhs = rhs
        while rhs != 0 {
            (lhs, rhs) = (rhs, lhs % rhs)
        }
        return lhs
    }

    private static func compareNumbers(
        _ lhs: ToolArgumentJSONValue,
        _ rhs: ToolArgumentJSONValue
    ) -> ComparisonResult? {
        switch (lhs, rhs) {
        case (.int(let lhs), .int(let rhs)):
            return compareIntegers(lhs, rhs)
        case (.double(let lhs), .double(let rhs)):
            guard lhs.isFinite, rhs.isFinite else { return nil }
            if lhs < rhs { return .orderedAscending }
            if lhs > rhs { return .orderedDescending }
            return .orderedSame
        case (.int(let lhs), .double(let rhs)):
            return compareInteger(lhs, to: rhs)
        case (.double(let lhs), .int(let rhs)):
            guard let inverse = compareInteger(rhs, to: lhs) else { return nil }
            switch inverse {
            case .orderedAscending:
                return .orderedDescending
            case .orderedDescending:
                return .orderedAscending
            case .orderedSame:
                return .orderedSame
            }
        default:
            return nil
        }
    }

    private static func compareInteger(
        _ lhs: Int,
        to rhs: Double
    ) -> ComparisonResult? {
        guard rhs.isFinite else { return nil }
        if let rhs = Int(exactly: rhs) {
            return compareIntegers(lhs, rhs)
        }
        if rhs >= Double(Int.max) {
            return .orderedAscending
        }
        if rhs < Double(Int.min) {
            return .orderedDescending
        }
        let truncated = Int(rhs)
        if lhs < truncated { return .orderedAscending }
        if lhs > truncated { return .orderedDescending }
        return Double(lhs) < rhs ? .orderedAscending : .orderedDescending
    }

    private static func compareIntegers(
        _ lhs: Int,
        _ rhs: Int
    ) -> ComparisonResult {
        if lhs < rhs { return .orderedAscending }
        if lhs > rhs { return .orderedDescending }
        return .orderedSame
    }

    private static func number(
        _ value: ToolArgumentJSONValue?
    ) -> Double? {
        switch value {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }
}
