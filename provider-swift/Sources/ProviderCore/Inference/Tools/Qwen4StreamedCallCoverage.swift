// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer

/// The tools whose Qwen4 `auto` calls may leave while they are generated:
/// those for which every call the grammar can write satisfies the caller's
/// declaration as OpenRouter's validator reads it (Draft 7).
///
/// A streamed argument cannot be repaired or taken back, so compiling is not
/// enough. The grammar drops what it cannot spell (`format: regex`, a bound or
/// `format` inside an array or object, every assertion of a parameter read
/// leniently) and reads a type name in any letter case, where the validator
/// does not. This is therefore an allow-list over the declaration as sent: any
/// keyword, type or shape not named here holds the tool's calls until they are
/// complete and checked, as before.
enum Qwen4StreamedCallCoverage {
    /// `DARKBLOOM_QWEN4_STREAM_TOOL_CALLS`: `0`, `off`, `false` or `no`
    /// (trimmed, any case) holds every Qwen4 call until it is complete and
    /// checked. Read once per process.
    static let environmentKey = "DARKBLOOM_QWEN4_STREAM_TOOL_CALLS"
    static let enabledInProcess = isEnabled(environment: ProcessInfo.processInfo.environment)

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static func isEnabled(environment: [String: String]) -> Bool {
        !ToolOutputLeniencySwitch.isOff(environment[environmentKey])
    }

    /// The fewest output tokens a request may be limited to and still stream
    /// its calls: a call the limit cuts is left open, so a short limit keeps
    /// today's whole calls. A request that sets none has the model's default.
    static let minimumOutputTokens = 4_096

    /// How a Qwen4 request's calls leave.
    enum Delivery: Sendable {
        /// The covered tools' calls stream; every other call leaves whole.
        case streams(Qwen4StreamedCalls)
        /// Every call leaves whole, for this reason.
        case holds(Qwen4StreamedCallCounters.Reason)

        var calls: Qwen4StreamedCalls? {
            if case .streams(let calls) = self { return calls }
            return nil
        }
    }

    /// Decided once the sampler has its constraint; nil for another model.
    /// `request.maxTokens` is the output the engine will run to.
    static func delivery(
        prepared: ToolChoicePromptPolicy.Prepared, request: OpenAIChatCompletionRequest,
        constraint: (any CBv2TokenConstraint)?, modelType: String?,
        counters: Qwen4StreamedCallCounters = .shared
    ) -> Delivery? {
        guard ToolArgumentGrammar.qwen4ModelTypes.contains(modelType ?? ""), prepared.tools?.isEmpty == false
        else { return nil }
        guard override ?? enabledInProcess, ToolCallSchemaGuard.isEnabled, ToolStreamPreparation.streamsToolCallsByDefault
        else { return .holds(.switchedOff) }
        guard prepared.clientStreams, request.streamToolCallDeltas else { return .holds(.clientDoesNotStream) }
        guard prepared.mode == .auto else { return .holds(.forcedChoice) }
        guard request.stop?.isEmpty != false else { return .holds(.clientStops) }
        guard let limit = request.maxTokens, limit >= minimumOutputTokens else { return .holds(.shortOutputLimit) }
        // Without the caller's own declarations nothing here is known to be
        // what the validator will read.
        guard let declared = prepared.declaredTools else { return .holds(.noDeclarations) }
        guard let constraint = constraint as? QwenStrictToolConstraint else { return .holds(.noGrammar) }
        let held = constraint.schema.toolsHeldAsDeclared
        let covered = declared.filter { tool in
            held.contains(tool.function.name) && prepared.allowedToolNames.contains(tool.function.name)
                && covers(tool.function.parameters)
        }.map(\.function.name)
        guard !covered.isEmpty else { return .holds(.schema) }
        return .streams(Qwen4StreamedCalls(covered: Set(covered), replay: constraint.replay(), model: request.model,
                                           counters: counters))
    }

    /// Whether every call the grammar writes for `parameters` satisfies them.
    static func covers(_ parameters: MLXLMCommon.JSONValue?) -> Bool {
        guard case .object(let root)? = parameters else { return false }
        return coversObject(root, isRoot: true)
    }

    /// Keywords no validator asserts.
    private static let annotations: Set<String> = [
        "description", "title", "default", "examples", "$comment", "deprecated", "readOnly", "writeOnly",
    ]
    /// Names every JavaScript object already has: a validator that looks a key
    /// up through them finds one the call never wrote.
    private static let inheritedNames: Set<String> = [
        "constructor", "toString", "toLocaleString", "valueOf", "hasOwnProperty", "isPrototypeOf",
        "propertyIsEnumerable", "__proto__", "__defineGetter__", "__defineSetter__", "__lookupGetter__",
        "__lookupSetter__",
    ]
    private static let integerBounds: Set<String> = ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"]

    private static func assertions(_ node: [String: MLXLMCommon.JSONValue]) -> Set<String> {
        Set(node.keys).subtracting(annotations)
    }

    private static func coversObject(_ node: [String: MLXLMCommon.JSONValue], isRoot: Bool) -> Bool {
        var keywords = assertions(node)
        if isRoot { keywords.remove("$schema") }
        guard keywords.isSubset(of: ["type", "properties", "required", "additionalProperties"]),
              node["type"] == .string("object"), case .object(let properties)? = node["properties"],
              isRoot || !properties.isEmpty else { return false }
        // The grammar writes declared keys only, so either value holds.
        switch node["additionalProperties"] {
        case nil, .bool?: break
        default: return false
        }
        switch node["required"] {
        case nil: break
        case .array(let names)?:
            guard names.allSatisfy({ name in
                // By bytes: a dictionary also finds a canonically equal name.
                guard case .string(let name) = name, ToolChoicePromptPolicy.isValidFunctionName(name) else { return false }
                return properties[name] != nil
            }) else { return false }
        default: return false
        }
        return properties.allSatisfy { name, schema in
            guard !inheritedNames.contains(name), ToolChoicePromptPolicy.isValidFunctionName(name),
                  case .object(let value) = schema else { return false }
            return coversValue(value, isParameter: isRoot)
        }
    }

    /// `isParameter`: the value is a whole parameter, whose integer bounds the
    /// grammar spells. Inside a JSON value it admits any integer.
    private static func coversValue(_ node: [String: MLXLMCommon.JSONValue], isParameter: Bool) -> Bool {
        guard case .string(let type)? = node["type"] else { return false }
        let keywords = assertions(node).subtracting(["type"])
        switch type {
        case "string":
            guard !keywords.isEmpty else { return true }
            guard keywords == ["enum"], case .array(let values)? = node["enum"], !values.isEmpty else { return false }
            return values.allSatisfy(isPlainChoice)
        case "boolean", "number":
            return keywords.isEmpty
        case "integer":
            guard !keywords.isEmpty else { return true }
            return isParameter && keywords.isSubset(of: integerBounds) && admitsBoundedInteger(node)
        case "array":
            guard keywords.isSubset(of: ["items", "minItems", "maxItems"]), case .object(let items)? = node["items"],
                  let minimum = itemCount(node["minItems"], default: 0),
                  let maximum = itemCount(node["maxItems"], default: ToolConstraintSchemaCompiler.maxArrayItems),
                  minimum <= maximum else { return false }
            return coversValue(items, isParameter: false)
        case "object":
            return coversObject(node, isRoot: false)
        default:
            return false
        }
    }

    /// A choice whose text comes back from its call frame as it was declared.
    private static func isPlainChoice(_ value: MLXLMCommon.JSONValue) -> Bool {
        guard case .string(let text) = value, !text.isEmpty else { return false }
        let bytes = Array(text.utf8)
        guard !bytes.contains(10), !bytes.contains(13) else { return false }
        return !QwenStrictToolSchema.containsFramingMarker(bytes, forbidding: QwenStrictToolGrammar.forbiddenMarkers)
    }

    private static func itemCount(_ value: MLXLMCommon.JSONValue?, default missing: Int) -> Int? {
        guard let value else { return missing }
        guard case .int(let count) = value, (0...ToolConstraintSchemaCompiler.maxArrayItems).contains(count) else {
            return nil
        }
        return count
    }

    /// Whole-number bounds that leave an integer every JSON reader holds
    /// exactly. An exclusive bound must be one too: past that range the next
    /// integer reads as the bound itself. An inclusive one may lie outside it.
    private static func admitsBoundedInteger(_ node: [String: MLXLMCommon.JSONValue]) -> Bool {
        let limit = 999_999_999_999_999
        var low = -limit, high = limit
        for key in integerBounds {
            guard let value = node[key] else { continue }
            guard case .int(let bound) = value,
                  !key.hasPrefix("exclusive") || (-limit...limit).contains(bound) else { return false }
            switch key {
            case "minimum": low = max(low, bound)
            case "exclusiveMinimum": low = max(low, bound + 1)
            case "maximum": high = min(high, bound)
            default: high = min(high, bound - 1)
            }
        }
        return low <= high
    }
}
