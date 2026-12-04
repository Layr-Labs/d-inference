// Copyright © 2026 Eigen Labs.
import Foundation

/// A forced call (`tool_choice` `required` or a named function) whose
/// parameters fall outside the subset `ToolConstraintSchemaCompiler` compiles
/// (`anyOf`/`oneOf`/`allOf`, `pattern`, `format`, string lengths, numeric
/// bounds, number enums, arrays of more than 16 items, property names outside
/// `^[a-zA-Z0-9_-]{1,64}$`, a schema for `additionalProperties`) is served on
/// the families that force a call without a schema grammar: Qwen 3.5–3.8 and
/// Nemotron prompt-force it, Qwen4 frames it natively
/// (`Qwen4NativeToolConstraint`). The call's name, presence and cardinality
/// are still held as for every forced call; its arguments are checked against
/// the declared schema (Draft 7, `ToolConstraintValidation.validateJSONSchema`).
/// A call that misses that schema leaves as generated, as an `auto` call
/// without `strict` does; a `strict` function's call is still refused.
/// The compiled subset keeps its own check whenever it compiles.
///
/// `DARKBLOOM_FORCED_TOOL_WIDEN=0` (or `false`, `no`, `off`; read once per
/// process) refuses such a request before generation again (HTTP 400,
/// `unsupported_forced_tool_choice`). Other families' forced calls need the
/// compiled schema for their grammar and are refused as before.
enum ForcedToolWiden {
    static let environmentKey = "DARKBLOOM_FORCED_TOOL_WIDEN"

    static let enabledInProcess = enabled(in: ProcessInfo.processInfo.environment)

    static func enabled(in environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var isEnabled: Bool { override ?? enabledInProcess }

    /// The families that force a call without a schema grammar.
    static func applies(modelId: String, modelType: String?) -> Bool {
        let context = ChatTemplateFixContext(modelId: modelId, modelType: modelType)
        let type = modelType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Qwen35TemplateFix.applies(to: context)
            || ["qwen4_exp", "qwen4_exp_text", "qwen4_moe", "qwen4_moe_text", "nemotron_h"].contains(type)
    }
}
