// Copyright © 2026 Eigen Labs.

import Foundation
import Jinja
import ProviderCoreFoundation

/// F28: Qwen4-35B-A3B's tool declarations in the client's member order, as
/// far as a coordinator-sorted body still tells it.
///
/// When the coordinator repairs a body it re-encodes it from Go maps, so every
/// object arrives with its members sorted by key; arrays keep their order.
/// Qwen4 prints each declaration as the body sent it
/// (`TemplateJSONOrder.Evidence.declarations`), and the model reads a schema's
/// property order as the order of its arguments. On QUAL's fuzz v3 (grammar
/// off) sorted declarations lost targeting (57/60 against 60/60 as sent) and
/// added a spurious second call on `bh-required` and `bh-parallel`. The
/// restore rebuilds each declaration from what the sort leaves:
/// - a schema's `properties`: the keys its `required` array lists, in that
///   array's order (the client's), then the others sorted;
/// - the conventional member order of an OpenAI declaration (`type`,
///   `function`; `name`, `description`, `parameters`, `strict`) and of a JSON
///   Schema node (`type`, `description`, `properties`, `required`, ...), the
///   other members after them, sorted.
/// Restored, the same run targeted 59/60 with no spurious second call;
/// Exacto's differences were within prompt-order noise. The coordinator
/// keeping the order (#919) is the real fix.
///
/// It applies to a coordinator request the coordinator did not plan
/// (`ChatTemplateControls.servingCoordinatorRequest`; no plan renders
/// Qwen4's prompts, `PromptContractIdentity.qwen4MoEModelTypes`) on a
/// `qwen4_moe` build, whose body lists the members of its top level and of
/// every object in `tools` in key order (`isKeySorted`). A body whose order
/// its client set (the local API; a coordinator that forwards the caller's
/// bytes) renders as sent.
///
/// `DARKBLOOM_TOOL_ORDER_RESTORE`: on unless `0`, `false`, `no` or `off`
/// (trimmed, any case); read once per process; the LaunchAgent forwards it.
enum ToolOrderRestore {
    static let environmentKey = "DARKBLOOM_TOOL_ORDER_RESTORE"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }

    static let toolKeys = ["type", "function"]
    static let functionKeys = ["name", "description", "parameters", "strict"]
    static let schemaKeys = [
        "type", "description", "properties", "required", "additionalProperties", "items", "enum", "anyOf", "oneOf",
        "allOf",
    ]

    /// Go's key order: by UTF-8 bytes (code points).
    static func precedes(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.lexicographicallyPrecedes(rhs.utf8) }

    /// Whether `body`'s top-level members and every object in its `tools`
    /// list their members in key order, as the coordinator's re-encoding
    /// does: some object holds two or more, and none is out of order. A
    /// client's own body (a declaration writes `type` before `function`)
    /// almost never is.
    static func isKeySorted(tools: [Value], body: Data) -> Bool {
        var multiMember = false
        guard tools.allSatisfy({ isKeySorted($0, multiMember: &multiMember) }), multiMember,
              let names = try? NemotronSuperOrderedJSON.memberNames(of: body)
        else { return false }
        return zip(names, names.dropFirst()).allSatisfy { precedes($0, $1) }
    }

    private static func isKeySorted(_ value: Value, multiMember: inout Bool) -> Bool {
        switch value {
        case .object(let members):
            let keys = Array(members.keys)
            if keys.count > 1 { multiMember = true }
            guard zip(keys, keys.dropFirst()).allSatisfy({ precedes($0, $1) }) else { return false }
            return members.values.allSatisfy { isKeySorted($0, multiMember: &multiMember) }
        case .array(let items):
            return items.allSatisfy { isKeySorted($0, multiMember: &multiMember) }
        default:
            return true
        }
    }

    /// `evidence` with its declarations restored for a Qwen4 request it marks
    /// (`Evidence.restoresDeclarationOrder`); any other as it is.
    static func restoring(_ evidence: TemplateJSONOrder.Evidence, modelType: String?) -> TemplateJSONOrder.Evidence {
        guard evidence.restoresDeclarationOrder, let declarations = evidence.declarations,
              let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              PromptContractIdentity.qwen4MoEModelTypes.contains(type)
        else { return evidence }
        var copy = evidence
        copy.declarations = declarations.map(restoreTool)
        return copy
    }

    /// One declaration: its wrapper and function members in the conventional
    /// order, its `parameters` restored as a schema.
    static func restoreTool(_ tool: Value) -> Value {
        guard case .object(var members) = tool else { return tool }
        if case .object(var function)? = members["function"] {
            if let parameters = function["parameters"], case .object = parameters {
                function["parameters"] = restoreSchema(parameters)
            }
            members["function"] = .object(ordered(function, first: functionKeys))
        }
        return .object(ordered(members, first: toolKeys))
    }

    /// A schema and everything under it: `properties` by `required`, then
    /// sorted; a node with `type` or `properties` in the conventional order.
    static func restoreSchema(_ node: Value) -> Value {
        switch node {
        case .array(let items):
            return .array(items.map(restoreSchema))
        case .object(let members):
            var restored = OrderedDictionary<String, Value>()
            for (key, value) in members {
                if key == "properties", case .object(let properties) = value {
                    var required: [String] = []
                    if case .array(let names)? = members["required"] {
                        for case .string(let name) in names where properties[name] != nil && !required.contains(name) {
                            required.append(name)
                        }
                    }
                    let others = properties.keys.filter { !required.contains($0) }.sorted(by: precedes)
                    var reordered = OrderedDictionary<String, Value>()
                    for name in required + others { reordered[name] = restoreSchema(properties[name]!) }
                    restored[key] = .object(reordered)
                } else {
                    restored[key] = restoreSchema(value)
                }
            }
            guard restored["type"] != nil || restored["properties"] != nil else { return .object(restored) }
            return .object(ordered(restored, first: schemaKeys))
        default:
            return node
        }
    }

    /// `members` with `first` (those present) leading, in that order, then the rest sorted.
    private static func ordered(_ members: OrderedDictionary<String, Value>, first: [String]) -> OrderedDictionary<String, Value> {
        let head = first.filter { members[$0] != nil }
        let tail = members.keys.filter { !head.contains($0) }.sorted(by: precedes)
        var result = OrderedDictionary<String, Value>()
        for key in head + tail { result[key] = members[key] }
        return result
    }
}
