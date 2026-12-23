// Copyright © 2026 Eigen Labs.

import Foundation
import Logging
import MLXLMCommon
import MLXLMServer

/// No tool call leaves this Mac with arguments OpenRouter's tool-call
/// validator would count as a schema mismatch.
///
/// OpenRouter parses every returned call's `arguments` and validates them with
/// `@cfworker/json-schema` (Draft 7) against the request's own
/// `tools[].function.parameters`, for every request that declares tools,
/// whatever `tool_choice`, `strict` or streaming say. Before this guard an
/// `auto` call without `strict` left as generated once any byte of the
/// response had left (a thought past its hold, answer text, an earlier call),
/// and `nullable: true` admitted null although Draft 7 has no such keyword.
/// With the guard (on by default), every call of every model and mode is
/// checked against the declaration as received, with Draft 7's reading:
///
/// * a call that passes leaves as it is;
/// * one that a deterministic, meaning-preserving repair brings into the
///   schema leaves repaired (`repair`): an undeclared key under
///   `additionalProperties: false` or a `null` for an optional key that does
///   not admit null is left out (the missing optional), a string that spells
///   exactly the declared non-string literal is read as it (`"5"` for an
///   integer, `"true"` for a boolean), a string that matches exactly one enum
///   member but for letter case becomes that member, a lone value where an
///   array is declared becomes a one-item array, a repeated key keeps the
///   value a JSON parser keeps (the last), and under Draft 7 a `null` that
///   only OpenAPI `nullable` admitted on a string is the empty string;
/// * otherwise, while nothing of the response has left, the call is refused
///   as model noncompliance (422 `tool_noncompliance`), so the same-Mac retry
///   or the coordinator's failover serves the request again; after the
///   response started it is dropped, never sent, and the response finishes
///   with the calls that passed (or `stop`). Forced choices keep their
///   refusal.
///
/// `auto` calls no longer stream unchecked fragments under the guard
/// (`ToolStreamPreparation`): each call leaves whole once checked. Every
/// failure is counted per model and cause (`ToolCallSchemaCounters`, local
/// `/metrics`) and sent as a telemetry event.
///
/// `DARKBLOOM_TOOL_CALL_SCHEMA_GUARD`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any case), which restores the earlier rules. Read once per
/// process; the LaunchAgent forwards it; tests set `enabled`.
///
/// `DARKBLOOM_TOOL_ARGS_DRAFT7_NULLABLE`: the model types whose checks and
/// call grammars read `nullable` as Draft 7 does (no null). Unset: Gemma 4 and
/// Qwen4, the families the coordinator forwards original declarations for; an
/// on word: every type; an off word: none; otherwise a comma-separated list of
/// `model_type`s. Unset lists Gemma 4 and Qwen4
/// (`defaultDraft7NullableTypes`). A type whose declarations arrive rewritten
/// (the coordinator folds `["string","null"]` into `nullable`) should stay off
/// this list until its originals are forwarded: it would only over-constrain
/// (a null the caller allowed refused), never let a mismatch through.
enum ToolCallSchemaGuard {
    static let environmentKey = "DARKBLOOM_TOOL_CALL_SCHEMA_GUARD"
    static let draft7NullableEnvironmentKey = "DARKBLOOM_TOOL_ARGS_DRAFT7_NULLABLE"

    @TaskLocal static var enabled = !ToolOutputLeniencySwitch.isOff(
        ProcessInfo.processInfo.environment[environmentKey])

    static var isEnabled: Bool { enabled }

    private static let logger = Logger(label: "darkbloom.tool-call-schema-guard")

    /// The families whose coordinator forwards their callers' own
    /// declarations by default (`EIGENINFERENCE_FORWARD_ORIGINAL_TOOL_SCHEMAS`):
    /// Gemma 4 and Qwen4.
    static let defaultDraft7NullableTypes: Set<String> = [
        "gemma4", "gemma4_text", "qwen4_moe", "qwen4_moe_text", "qwen4_exp", "qwen4_exp_text",
    ]

    enum NullableSetting: Sendable, Equatable {
        case none
        case all
        case types(Set<String>)
    }

    static func nullableSetting(_ raw: String?) -> NullableSetting {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !value.isEmpty
        else { return .types(defaultDraft7NullableTypes) }
        if ["0", "off", "false", "no", "none"].contains(value) { return .none }
        if ["1", "on", "true", "yes", "all"].contains(value) { return .all }
        return .types(Set(value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }))
    }

    @TaskLocal static var draft7NullableSetting = nullableSetting(
        ProcessInfo.processInfo.environment[draft7NullableEnvironmentKey])

    /// Whether `modelType`'s tool calls read `nullable` as Draft 7 does.
    static func readsDraft7Nullable(modelType: String?) -> Bool {
        switch draft7NullableSetting {
        case .none: return false
        case .all: return true
        case .types(let types):
            guard let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
            return types.contains(type)
        }
    }

    // MARK: - Causes

    /// Why a call failed its check, as counted (`ToolCallSchemaCounters`).
    enum Cause: String, CaseIterable, Sendable {
        case undeclaredName = "undeclared_name"
        case duplicateKey = "duplicate_key"
        case required
        case additionalProperties = "additional_properties"
        case type
        case nullable
        case enumeration = "enum"
        case format
        case pattern
        case bounds
        case combinator
        case other
    }

    /// What the guard did with a failing call.
    enum Action: String, CaseIterable, Sendable {
        case repaired
        case refused
        case dropped
    }

    // MARK: - Check

    /// The declaration a call is checked against: the caller's as received,
    /// else the prepared tools.
    static func declaredSchema(named name: String, prepared: ToolChoicePromptPolicy.Prepared)
        -> MLXLMCommon.JSONValue??
    {
        guard prepared.allowedToolNames.contains(name),
              let tool = (prepared.declaredTools ?? prepared.tools)?.first(where: { $0.function.name == name })
        else { return nil }
        return .some(tool.function.parameters)
    }

    /// Whether `arguments` satisfy `schema` as OpenRouter's validator reads
    /// them: Draft 7 (`nullable` per `draft7`), formats and patterns
    /// asserted. An assertion this Mac cannot decide passes, as before.
    /// `assertsFormats` false leaves out what no call grammar holds: formats
    /// and non-literal patterns.
    static func satisfies(_ arguments: [String: MLXLMCommon.JSONValue], schema: MLXLMCommon.JSONValue?,
                          draft7: Bool, assertsFormats: Bool = true) -> Bool {
        guard let schema else { return true }
        return ToolConstraintValidation.$draft7Nullable.withValue(draft7) {
            ToolConstraintValidation.$checksFormats.withValue(assertsFormats) {
                ToolConstraintValidation.$formatInputLimit.withValue(ToolConstraintValidation.guardFormatInputBytes) {
                    JSPatternRegex.$override.withValue(assertsFormats) {
                        ToolConstraintValidation.jsonSchemaVerdict(.object(arguments), jsonSchema: schema) != .fail
                    }
                }
            }
        }
    }

    /// The outcome of one call's check.
    enum Outcome: Equatable {
        case pass(ToolCall)
        case repaired(ToolCall, Cause)
        case fail(Cause)
    }

    static func check(_ call: ToolCall, prepared: ToolChoicePromptPolicy.Prepared, modelType: String?,
                      assertsFormats: Bool = true) -> Outcome {
        let name = call.function.name
        guard let declared = declaredSchema(named: name, prepared: prepared) else { return .fail(.undeclaredName) }
        let draft7 = readsDraft7Nullable(modelType: modelType)
        let schema = declared.map(inlined)
        // The wire carries every member; a JSON parser keeps the last of a
        // repeated name, the dictionary view the first.
        let duplicate = hasDuplicateKeys(call)
        if !duplicate, satisfies(call.function.arguments, schema: schema, draft7: draft7, assertsFormats: assertsFormats) {
            return .pass(call)
        }
        let lastWins = lastWinsArguments(call)
        let cause: Cause = duplicate ? .duplicateKey : diagnose(.object(lastWins), schema: schema, draft7: draft7)
        let repairedValue: MLXLMCommon.JSONValue = schema.map {
            repair(.object(lastWins), schema: $0, draft7: draft7, depth: 0)
        } ?? .object(lastWins)
        guard case .object(let repaired) = repairedValue,
              satisfies(repaired, schema: schema, draft7: draft7, assertsFormats: assertsFormats),
              let rebuilt = rebuilt(call, arguments: repaired)
        else { return .fail(cause) }
        return .repaired(rebuilt, cause)
    }

    /// `calls`, each checked: passing and repaired calls stay (repaired ones
    /// replaced); a failing call is refused (thrown) while nothing has left
    /// or for a forced choice, and dropped from an `auto` response that has
    /// started or that the token limit cut. Counts every failure.
    ///
    /// A first attempt Gemma 4 may resample (`GemmaFormatResample`) or retry on
    /// its chosen tool (`GemmaChosenToolRetry`) is told why its calls were
    /// refused, as `ToolConstraintValidation.validate` tells it, unless the
    /// token limit ended the attempt (`truncated`).
    static func settle(_ calls: [ToolCall], prepared: ToolChoicePromptPolicy.Prepared, modelID: String?,
                       modelType: String?, responseStarted: Bool, cutAtLimit: Bool = false,
                       truncated: Bool = false) throws -> [ToolCall] {
        guard isEnabled, !calls.isEmpty else { return calls }
        let row = prepared.refusalRow
        row?.clearRefusal()
        var kept: [ToolCall] = []
        kept.reserveCapacity(calls.count)
        do {
            for call in calls {
                if let admitted = try admit(call, prepared: prepared, modelID: modelID, modelType: modelType,
                                            responseStarted: responseStarted, cutAtLimit: cutAtLimit) {
                    kept.append(admitted)
                }
            }
        } catch {
            if let row, !responseStarted, !truncated {
                let formatAlone = calls.allSatisfy {
                    if case .fail = check($0, prepared: prepared, modelType: modelType, assertsFormats: false) { false } else { true }
                }
                row.noteRefusal(of: calls, allowed: prepared.allowedToolNames, formatAlone: formatAlone)
            }
            throw error
        }
        return kept
    }

    /// One call: the call to send (as is or repaired), nil to drop it, or a
    /// refusal.
    static func admit(_ call: ToolCall, prepared: ToolChoicePromptPolicy.Prepared, modelID: String?,
                      modelType: String?, responseStarted: Bool, cutAtLimit: Bool = false) throws -> ToolCall? {
        guard isEnabled else { return call }
        switch check(call, prepared: prepared, modelType: modelType) {
        case .pass(let call):
            return call
        case .repaired(let repaired, let cause):
            ToolCallSchemaCounters.shared.record(model: modelID, cause: cause, action: .repaired)
            return repaired
        case .fail(let cause):
            let drops = cutAtLimit || (responseStarted && prepared.mode == .auto)
            ToolCallSchemaCounters.shared.record(model: modelID, cause: cause, action: drops ? .dropped : .refused)
            if drops {
                // The model and the cause alone, never the call.
                logger.notice("Tool call left out: it broke its declared schema", metadata: [
                    "model": .string(modelID ?? "unknown"), "cause": .string(cause.rawValue),
                    "cut_at_limit": .stringConvertible(cutAtLimit)])
                return nil
            }
            throw MultiModelBatchSchedulerEngineError.toolChoiceViolation(
                cause == .undeclaredName ? ToolNoncomplianceCheck.undeclaredNameViolation
                    : ToolNoncomplianceCheck.schemaViolation)
        }
    }

    // MARK: - Wire members

    private static func scalarKey(_ name: String) -> [UInt32] { name.unicodeScalars.map(\.value) }

    static func hasDuplicateKeys(_ call: ToolCall) -> Bool {
        guard let pairs = call.function.argumentPairs else { return false }
        var seen = Set<[UInt32]>()
        for pair in pairs where !seen.insert(scalarKey(pair.name)).inserted { return true }
        return false
    }

    /// The members as a JSON parser reads the wire: the last of a repeated
    /// name wins.
    static func lastWinsArguments(_ call: ToolCall) -> [String: MLXLMCommon.JSONValue] {
        guard let pairs = call.function.argumentPairs else { return call.function.arguments }
        var out: [String: MLXLMCommon.JSONValue] = [:]
        for pair in pairs { out[pair.name] = pair.value }
        return out
    }

    /// `call` with `arguments`, its members in the order the model wrote
    /// them where it kept one (a member it repeated at its last place).
    static func rebuilt(_ call: ToolCall, arguments: [String: MLXLMCommon.JSONValue]) -> ToolCall? {
        guard let pairs = call.function.argumentPairs else {
            return ToolCall(function: .init(name: call.function.name, arguments: arguments), id: call.id)
        }
        var lastIndex: [[UInt32]: Int] = [:]
        for (index, pair) in pairs.enumerated() { lastIndex[scalarKey(pair.name)] = index }
        var ordered: [ToolCall.ArgumentPair] = []
        for (index, pair) in pairs.enumerated() where lastIndex[scalarKey(pair.name)] == index {
            guard let value = arguments[pair.name] else { continue }
            ordered.append(.init(name: pair.name, value: value))
        }
        guard ordered.count == arguments.count,
              let function = try? ToolCall.Function(name: call.function.name, argumentPairs: ordered)
        else { return nil }
        return ToolCall(function: function, id: call.id)
    }

    // MARK: - Schema helpers

    private static func inlined(_ schema: MLXLMCommon.JSONValue) -> MLXLMCommon.JSONValue {
        var budget = QwenStrictToolSchema.maximumInlinedNodes
        return (try? QwenStrictToolSchema.inlineReferences(schema, budget: &budget)) ?? schema
    }

    private static func types(_ raw: MLXLMCommon.JSONValue?) -> Set<String> {
        switch raw {
        case .string(let type)?: return [type.lowercased()]
        case .array(let members)?:
            return Set(members.compactMap { if case .string(let t) = $0 { return t.lowercased() } else { return nil } })
        default: return []
        }
    }

    private static let combinators = ["anyOf", "oneOf", "allOf", "not", "if", "$ref", "$dynamicRef", "$recursiveRef"]

    /// Whether `schema` admits null as Draft 7 reads it (or, off Draft 7, with `nullable`).
    private static func admitsNull(_ object: [String: MLXLMCommon.JSONValue], draft7: Bool) -> Bool {
        if types(object["type"]).contains("null") { return true }
        if object["const"] == .null { return true }
        if case .array(let values)? = object["enum"], values.contains(.null) { return true }
        if !draft7, object["nullable"] == .bool(true) { return true }
        if object.keys.contains(where: { combinators.contains($0) }) { return true }
        return object["type"] == nil && object["enum"] == nil && object["const"] == nil
    }

    private static func matchesType(_ value: MLXLMCommon.JSONValue, _ type: String) -> Bool {
        switch (type, value) {
        case ("null", .null), ("boolean", .bool), ("object", .object), ("array", .array), ("string", .string),
             ("integer", .int), ("number", .int), ("number", .double): return true
        case ("integer", .double(let d)): return d.isFinite && d.rounded() == d
        default: return false
        }
    }

    /// JSON's own spelling of a non-string literal, or nil.
    private static func literal(_ text: String, for types: Set<String>) -> MLXLMCommon.JSONValue? {
        if types.contains("boolean"), text == "true" { return .bool(true) }
        if types.contains("boolean"), text == "false" { return .bool(false) }
        if types.contains("null"), text == "null" { return .null }
        guard types.contains("integer") || types.contains("number"), isJSONNumber(text) else { return nil }
        if let integer = Int(text), !text.contains("."), !text.lowercased().contains("e") { return .int(integer) }
        guard types.contains("number"), let double = Double(text), double.isFinite else { return nil }
        return .double(double)
    }

    /// RFC 8259 number syntax, at most 32 characters.
    static func isJSONNumber(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 32 else { return false }
        var i = 0
        func digit(_ j: Int) -> Bool { j < bytes.count && (48...57).contains(bytes[j]) }
        if bytes[i] == 45 { i += 1 }
        guard digit(i) else { return false }
        if bytes[i] == 48 { i += 1 } else { while digit(i) { i += 1 } }
        if i < bytes.count, bytes[i] == 46 {
            i += 1
            guard digit(i) else { return false }
            while digit(i) { i += 1 }
        }
        if i < bytes.count, bytes[i] == 101 || bytes[i] == 69 {
            i += 1
            if i < bytes.count, bytes[i] == 43 || bytes[i] == 45 { i += 1 }
            guard digit(i) else { return false }
            while digit(i) { i += 1 }
        }
        return i == bytes.count
    }

    // MARK: - Repair

    /// `value` with the guard's meaning-preserving repairs applied where
    /// `schema` (a plain node: no combinator or reference) refuses it. The
    /// caller re-checks the whole call; a repair that does not make it pass
    /// is never sent.
    static func repair(_ value: MLXLMCommon.JSONValue, schema: MLXLMCommon.JSONValue, draft7: Bool, depth: Int)
        -> MLXLMCommon.JSONValue
    {
        guard depth < 32, case .object(let node) = schema,
              !node.keys.contains(where: { combinators.contains($0) }) else { return value }
        let declared = types(node["type"])
        var value = value
        // A string spelling exactly the declared literal.
        if case .string(let text) = value, !declared.isEmpty, !declared.contains("string"),
           let read = literal(text, for: declared) {
            value = read
        }
        // A string an enum member spells but for letter case.
        if case .string(let text) = value, case .array(let options)? = node["enum"],
           !options.contains(.string(text)) {
            let folded = text.lowercased()
            let matches = options.filter { if case .string(let o) = $0 { return o.lowercased() == folded } else { return false } }
            if matches.count == 1 { value = matches[0] }
        }
        // A lone value where only an array is declared.
        if declared == ["array"], !matchesType(value, "array"), value != .null {
            value = .array([value])
        }
        // A null where only OpenAPI `nullable` admitted it on a string, which
        // Draft 7 does not read: the empty string, the declared type's own
        // "no value". (Qwen's call parser reads a `null`/`None` text that way
        // under `nullable`; a JSON null of an optional key is left out above.)
        if value == .null, draft7, declared == ["string"], node["nullable"] == .bool(true),
           !admitsNull(node, draft7: true) {
            value = .string("")
        }
        switch value {
        case .object(var members):
            let properties: [String: MLXLMCommon.JSONValue]
            if case .object(let declaredProperties)? = node["properties"] { properties = declaredProperties } else { properties = [:] }
            var required = Set<String>()
            if case .array(let names)? = node["required"] {
                for case .string(let name) in names { required.insert(name) }
            }
            let closed = node["additionalProperties"] == .bool(false) && node["patternProperties"] == nil
            for (key, member) in members {
                if let property = properties[key] {
                    if member == .null, !required.contains(key), case .object(let propertyNode) = property,
                       !admitsNull(propertyNode, draft7: draft7) {
                        members.removeValue(forKey: key)
                    } else {
                        members[key] = repair(member, schema: property, draft7: draft7, depth: depth + 1)
                    }
                } else if closed {
                    members.removeValue(forKey: key)
                } else if case .object? = node["additionalProperties"], let additional = node["additionalProperties"] {
                    members[key] = repair(member, schema: additional, draft7: draft7, depth: depth + 1)
                }
            }
            return .object(members)
        case .array(let items):
            guard let itemSchema = node["items"], case .object = itemSchema else { return value }
            return .array(items.map { repair($0, schema: itemSchema, draft7: draft7, depth: depth + 1) })
        default:
            return value
        }
    }

    // MARK: - Diagnosis

    /// The first broken assertion's family, for counting only.
    static func diagnose(_ value: MLXLMCommon.JSONValue, schema: MLXLMCommon.JSONValue?, draft7: Bool) -> Cause {
        guard let schema else { return .other }
        return ToolConstraintValidation.$formatInputLimit.withValue(ToolConstraintValidation.guardFormatInputBytes) {
            diagnose(value, schema: schema, draft7: draft7, depth: 0) ?? .other
        }
    }

    private static func diagnose(_ value: MLXLMCommon.JSONValue, schema: MLXLMCommon.JSONValue, draft7: Bool,
                                 depth: Int) -> Cause? {
        guard depth < 32, case .object(let node) = schema else {
            if case .bool(false) = schema { return .additionalProperties }
            return nil
        }
        if node.keys.contains(where: { ["anyOf", "oneOf", "allOf", "not", "if"].contains($0) }),
           !satisfies(["v": value], schema: .object(["type": .string("object"), "properties": .object(["v": schema])]),
                      draft7: draft7) {
            // A union is diagnosed by its own failure only when nothing plainer is.
            if node["type"] == nil, node["properties"] == nil, node["enum"] == nil { return .combinator }
        }
        if value == .null {
            if node["nullable"] == .bool(true), draft7, !admitsNull(node, draft7: true) { return .nullable }
            if !admitsNull(node, draft7: draft7) { return .type }
            return nil
        }
        let declared = types(node["type"])
        if !declared.isEmpty, !declared.contains(where: { matchesType(value, $0) }) { return .type }
        if case .array(let options)? = node["enum"], !options.contains(value) { return .enumeration }
        if let constant = node["const"], constant != value { return .enumeration }
        switch value {
        case .object(let members):
            if case .array(let names)? = node["required"] {
                for case .string(let name) in names where members[name] == nil { return .required }
            }
            let properties: [String: MLXLMCommon.JSONValue]
            if case .object(let declaredProperties)? = node["properties"] { properties = declaredProperties } else { properties = [:] }
            for (key, member) in members.sorted(by: { $0.key < $1.key }) {
                if let property = properties[key] {
                    if let cause = diagnose(member, schema: property, draft7: draft7, depth: depth + 1) { return cause }
                } else if node["additionalProperties"] == .bool(false), node["patternProperties"] == nil {
                    return .additionalProperties
                } else if let additional = node["additionalProperties"],
                          let cause = diagnose(member, schema: additional, draft7: draft7, depth: depth + 1) {
                    return cause
                }
            }
            if breaks(value, node, ["minProperties", "maxProperties"], draft7: draft7) { return .bounds }
        case .array(let items):
            if let itemSchema = node["items"], case .object = itemSchema {
                for item in items {
                    if let cause = diagnose(item, schema: itemSchema, draft7: draft7, depth: depth + 1) { return cause }
                }
            }
            if breaks(value, node, ["minItems", "maxItems", "uniqueItems", "contains"], draft7: draft7) { return .bounds }
        case .string(let text):
            if case .string(let format)? = node["format"],
               ToolConstraintValidation.formatAssertionSatisfied(text, format: format) == false { return .format }
            if breaks(value, node, ["pattern"], draft7: draft7) { return .pattern }
            if breaks(value, node, ["minLength", "maxLength"], draft7: draft7) { return .bounds }
        case .int, .double:
            if breaks(value, node, ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf"],
                      draft7: draft7) { return .bounds }
        default:
            break
        }
        if node.keys.contains(where: { ["anyOf", "oneOf", "allOf", "not", "if"].contains($0) }) { return .combinator }
        return nil
    }

    /// Whether `value` breaks `node`'s assertions among `keywords` (a node
    /// without any of them breaks none).
    private static func breaks(_ value: MLXLMCommon.JSONValue, _ node: [String: MLXLMCommon.JSONValue],
                               _ keywords: [String], draft7: Bool) -> Bool {
        let assertions = node.filter { keywords.contains($0.key) }
        guard !assertions.isEmpty else { return false }
        return !satisfies(["v": value], schema: .object(["type": .string("object"),
                                                         "properties": .object(["v": .object(assertions)])]),
                          draft7: draft7)
    }

    // MARK: - Grammar

    /// The Gemma 4 call grammar's declarations for `prepared` under the
    /// guard: the caller's declarations as received (else the prepared
    /// tools), each compiled as written, or, outside the compiled subset,
    /// widened to the superset the subset spells (`ForcedToolWiden`); with
    /// `nullable` read as Draft 7 does where `readsDraft7Nullable`, and each
    /// string's `format` spelled (`ToolStringFormat`). Nil when
    /// a declaration has neither form. `widened`: some call may need the
    /// check for what the grammar does not hold (it always runs).
    static func grammarTools(for prepared: ToolChoicePromptPolicy.Prepared, modelType: String?,
                             mode: ToolConstraintMode = .required) -> (compiled: [CompiledToolSchema], widened: Bool)? {
        // Only the functions the choice allows (a named choice: that one).
        guard let tools = (prepared.declaredTools ?? prepared.tools)?
                .filter({ prepared.allowedToolNames.contains($0.function.name) }),
              !tools.isEmpty else { return nil }
        let draft7 = readsDraft7Nullable(modelType: modelType)
        let gemma = Gemma4ToolConstraintContract.supports(modelType: modelType)
        return ToolConstraintSchemaCompiler.$gemmaIntegerCost.withValue(gemma) {
            ToolConstraintSchemaCompiler.$draft7Nullable.withValue(draft7) {
                ToolConstraintSchemaCompiler.$spellsFormats.withValue(true) {
                    if let asWritten = try? ToolConstraintSchemaCompiler.compile(tools: tools, mode: mode) {
                        return (asWritten, false)
                    }
                    return ResponseSchemaRewrite.$marksNullUnions.withValue(draft7) {
                        ForcedToolWiden.widenedTools(tools, mode: mode).map { ($0, true) }
                    }
                }
            }
        }
    }

    // MARK: - Telemetry

    static func emitTelemetry(model: String?, cause: Cause, action: Action) {
        TelemetryClient.shared.emit(telemetryEvent(model: model, cause: cause, action: action))
    }

    /// Every field is on `ProviderTelemetryBatch.allowedLabelKeys`, so a count
    /// keeps its cause and action in the batch file.
    static func telemetryEvent(model: String?, cause: Cause, action: Action) -> TelemetryEvent {
        TelemetryEvent(
            source: .provider, severity: action == .repaired ? .info : .warn, kind: .engineHealth,
            message: "engine_v2: tool call schema guard"
        ).withFields([
            "component": .string("engine"),
            "operation": .string("tool_call_schema_guard"),
            "model": .string(model ?? "unknown"),
            "cause": .string(cause.rawValue),
            "action": .string(action.rawValue),
        ])
    }
}

/// Process-wide counts of tool calls the guard repaired, refused or dropped,
/// per model and cause. Counts only, never a call's content. Rendered on the
/// local `/metrics`.
final class ToolCallSchemaCounters: @unchecked Sendable {
    static let shared = ToolCallSchemaCounters()

    struct Key: Hashable, Sendable {
        let model: String
        let cause: ToolCallSchemaGuard.Cause
        let action: ToolCallSchemaGuard.Action
    }

    private let lock = NSLock()
    private var counts: [Key: UInt64] = [:]
    /// Bounded: a model id beyond this many distinct ones counts as `other`.
    private static let maximumModels = 64

    func record(model: String?, cause: ToolCallSchemaGuard.Cause, action: ToolCallSchemaGuard.Action,
                emits: Bool = true) {
        lock.withLock {
            var name = model ?? "unknown"
            let models = Set(counts.keys.map(\.model))
            if !models.contains(name), models.count >= Self.maximumModels { name = "other" }
            counts[Key(model: name, cause: cause, action: action), default: 0] &+= 1
        }
        if emits { ToolCallSchemaGuard.emitTelemetry(model: model, cause: cause, action: action) }
    }

    var snapshot: [Key: UInt64] { lock.withLock { counts } }

    func reset() { lock.withLock { counts.removeAll() } }

    var prometheusMetrics: String {
        let counts = snapshot
        var out = "# HELP darkbloom_tool_call_schema_failures_total Tool calls that failed the declared schema"
            + " (OpenRouter's Draft 7 reading), by model, cause and what the guard did.\n"
            + "# TYPE darkbloom_tool_call_schema_failures_total counter\n"
        for (key, value) in counts.sorted(by: { ($0.key.model, $0.key.cause.rawValue, $0.key.action.rawValue)
            < ($1.key.model, $1.key.cause.rawValue, $1.key.action.rawValue) }) {
            let model = key.model.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            out += "darkbloom_tool_call_schema_failures_total{model=\"\(model)\",cause=\"\(key.cause.rawValue)\","
                + "action=\"\(key.action.rawValue)\"} \(value)\n"
        }
        return out
    }
}
