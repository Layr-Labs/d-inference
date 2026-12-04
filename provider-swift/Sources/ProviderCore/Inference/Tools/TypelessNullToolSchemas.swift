// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon

/// A tool parameter that declares no `type` but lists `null` among its `enum`
/// or `const` values, compiled for a forced tool choice (`required` or a named
/// function) as the type those values share.
///
/// The provider's ingress repair (`ToolSchemaNormalization.ensureParameterTypes`)
/// types such a node before the constraint compiler sees it:
/// `{"enum":["a",null]}` becomes a nullable string, `{"enum":[null]}` and
/// `{"const":null}` the null type. Where that repair has not run (the local
/// API, MiMo's restored original declarations, a body the repair skips for its
/// size), the compiler read the node as a non-nullable string and refused the
/// request. With this switch on, the compiler infers what the repair would:
/// null alone is the null type; null beside values of one JSON type is that
/// type, nullable (numbers are `number`, as in the repair, so an enum of
/// numbers stays refused). A declared `type`, structure keywords, no null, or
/// values of several types compile as before, and so does every `auto` request:
/// the compiler applies it in its grammar modes only (`required`, named, `none`).
///
/// `DARKBLOOM_TOOL_SCHEMA_TYPELESS_NULL`: off unless exactly `1`. Read once per
/// process.
enum TypelessNullToolSchemas {
    static let environmentKey = "DARKBLOOM_TOOL_SCHEMA_TYPELESS_NULL"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    /// One task's setting in tests; nil reads `enabled`.
    @TaskLocal static var override: Bool?

    static func isEnabled(_ value: String?) -> Bool { value == "1" }

    /// The JSON type a typeless node's finite values give it when they include
    /// null; nil where the compiler keeps its own reading.
    static func kind(
        of object: [String: MLXLMCommon.JSONValue], finiteValues: [MLXLMCommon.JSONValue]?
    ) -> String? {
        guard override ?? enabled, object["type"] == nil, let finiteValues, finiteValues.contains(.null),
            !["properties", "additionalProperties", "items"].contains(where: { object[$0] != nil })
        else { return nil }
        var kinds = Set<String>()
        for value in finiteValues {
            switch value {
            case .null: continue
            case .string: kinds.insert("string")
            case .bool: kinds.insert("boolean")
            case .int, .double: kinds.insert("number")
            case .array: kinds.insert("array")
            case .object: kinds.insert("object")
            }
        }
        if kinds.isEmpty { return "null" }
        return kinds.count == 1 ? kinds.first : nil
    }
}
