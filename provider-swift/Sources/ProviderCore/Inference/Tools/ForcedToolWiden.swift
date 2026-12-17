// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer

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
/// MiMo, which also forces a call without a schema grammar and checks it
/// after generation, is served the same way.
///
/// The families whose forced call runs a schema grammar (Gemma 4, Inkling 2,
/// GPT-OSS; `widensGrammar`) get the declaration widened to what the subset
/// can spell instead (`widenedTools`): each tool that does not compile as
/// written is rewritten by `ResponseSchemaRewrite` (assertions the subset
/// cannot spell dropped, `oneOf` read as `anyOf`, nullable unions kept), and
/// the grammar holds that superset, so every argument the declaration
/// accepts can still be written. The arguments are then checked against the
/// declaration as sent, as above (`forcedSchemaWidened`). A tool the rewrite
/// cannot bring into the subset (an allow-all `{}` value, a union wider than
/// the grammar spells) is refused as before.
///
/// `DARKBLOOM_FORCED_TOOL_WIDEN=0` (or `false`, `no`, `off`; read once per
/// process) refuses such a request before generation again (HTTP 400,
/// `unsupported_forced_tool_choice`) on every family.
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
            || ["qwen4_exp", "qwen4_exp_text", "qwen4_moe", "qwen4_moe_text", "nemotron_h", "mimo_v2"].contains(type)
    }

    /// The families whose forced call runs a schema grammar over the
    /// compiled declaration: Gemma 4, Inkling 2, GPT-OSS.
    static func widensGrammar(modelId: String, modelType: String?) -> Bool {
        let context = ChatTemplateFixContext(modelId: modelId, modelType: modelType)
        return Gemma4TemplateFix.applies(to: context)
            || Inkling2PromptContract.applies(modelType: modelType)
            || GPTOSSForcedToolCalls.applies(to: context)
    }

    /// `tools` compiled for `mode`, each one that does not compile as written
    /// replaced by its widened declaration (`widenedParameters`). Nil when a
    /// tool cannot be widened into the subset.
    static func widenedTools(_ tools: [OpenAITool], mode: ToolConstraintMode) -> [CompiledToolSchema]? {
        var candidates: [OpenAITool] = []
        for tool in tools {
            if (try? ToolConstraintSchemaCompiler.compile(tools: [tool], mode: mode)) != nil {
                candidates.append(tool)
                continue
            }
            guard let parameters = widenedParameters(tool, mode: mode) else { return nil }
            var candidate = tool
            candidate.function.parameters = parameters
            candidates.append(candidate)
        }
        return try? ToolConstraintSchemaCompiler.compile(tools: candidates, mode: mode)
    }

    /// A tool's parameters rewritten into the compiled subset, admitting
    /// every instance the declaration admits: the exact rewrite first, then
    /// the one that drops the assertions the subset cannot spell. Every node
    /// must state what it accepts (`requireExplicitResponseTypes`), since the
    /// compiler reads an untyped node as a string, which would refuse values
    /// the declaration accepts. Nil when neither compiles.
    static func widenedParameters(_ tool: OpenAITool, mode: ToolConstraintMode) -> MLXLMCommon.JSONValue? {
        guard let parameters = tool.function.parameters else { return nil }
        let unrepaired = GPTOSSAutoToolGrammar.withoutUnionRepair(parameters, depth: 0, unwraps: 0)
        for relaxing in [false, true] {
            guard let rewritten = ResponseSchemaRewrite.subset(unrepaired, relaxingAssertions: relaxing) else { continue }
            var candidate = tool
            candidate.function.parameters = rewritten
            if (try? ToolConstraintSchemaCompiler.compile(tools: [candidate], mode: mode)) != nil,
               (try? ToolConstraintSchemaCompiler.requireExplicitResponseTypes(rewritten, path: "parameters")) != nil {
                return rewritten
            }
        }
        return nil
    }
}
