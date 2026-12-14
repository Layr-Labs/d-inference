// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer

/// Inkling 2 `tool_choice` `auto` calls are checked like `strict` ones until
/// the response starts (`ToolChoicePromptPolicy.Prepared.validatesAutoCallsBeforeStart`).
///
/// An `auto` call without `strict` leaves as generated, as OpenAI and vLLM
/// return it: a call to an undeclared function, or with arguments its schema
/// refuses, reaches the client, and OpenRouter counts it against the endpoint
/// (UnknownName, SchemaMismatch). While nothing of the response has left, such
/// a call is refused instead, as model noncompliance (422
/// `tool_noncompliance`), so Darkbloom can retry the request on another Mac.
/// By default the check ends once output leaves. The every-call opt-in
/// also checks complete frames after that point, when an error must end the
/// stream and cannot be retried. The heartbeat of a withheld thought does not start
/// it while `InklingToolHeartbeatHold` holds that heartbeat.
///
/// `DARKBLOOM_INKLING_AUTO_CALL_CHECK`: unset or any other value checks;
/// `0`, `off`, `false` or `no` (trimmed, any letter case) returns every `auto`
/// call as generated, as in 0.10.19. Read once per process.
enum InklingAutoCallCheck {
    static let environmentKey = "DARKBLOOM_INKLING_AUTO_CALL_CHECK"
    static let enabled = InklingToolHeartbeatHold.isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    static let everyCallKey = "DARKBLOOM_INKLING_VALIDATE_EVERY_AUTO_CALL"
    static let everyCallEnabled = InklingAutoCallRetry.isEnabled(ProcessInfo.processInfo.environment[everyCallKey])

    /// The sampler can use the declarations captured before render repair. Keep
    /// the rendered prompt unchanged. Give local references one shared expansion
    /// budget. Unresolved tools stay outside the compiled subset. Do not splice
    /// a changed set of names into a request or fetch a reference externally.
    static func grammarTools(_ prepared: ToolChoicePromptPolicy.Prepared) -> [OpenAITool]? {
        grammarPlan(prepared, allowFree: false)?.typed
    }

    // A function with an unrestricted leaf must not disable checking of
    // every other function. Only the existing free-arguments switch permits
    // a name-only grammar. No retry is ever forced with this fallback.
    static func grammarPlan(_ prepared: ToolChoicePromptPolicy.Prepared, allowFree: Bool)
        -> (typed: [OpenAITool], free: [String])? {
        guard prepared.checksEveryInklingCall, let declared = prepared.declaredTools,
              !declared.isEmpty, declared.count == prepared.allowedToolNames.count,
              declared.count <= ToolConstraintSchemaCompiler.maxTools,
              declared.allSatisfy({ ToolChoicePromptPolicy.isValidFunctionName($0.function.name) }),
              Set(declared.map(\.function.name)) == prepared.allowedToolNames else { return nil }
        var budget = QwenStrictToolSchema.maximumInlinedNodes
        var result: [OpenAITool] = []
        var free: [String] = []
        for tool in declared {
            guard tool.type == "function", let schema = tool.function.parameters, budget > 0,
                  let resolved = try? QwenStrictToolSchema.inlineReferences(schema, budget: &budget,
                      simpleResourceOnly: true) else { return nil }
            let typed = ToolArgumentSchemas.typingFiniteValues(resolved, depth: 0)
            guard canConstrain(typed, depth: 0) else {
                guard allowFree else { return nil }
                free.append(tool.function.name)
                continue
            }
            var copy = tool
            copy.function.parameters = typed
            result.append(copy)
        }
        return (result, free)
    }

    /// The subset compiler assumes a string for a typeless leaf. Such
    /// a grammar would rule out valid numbers, booleans and nulls.
    private static func canConstrain(_ node: MLXLMCommon.JSONValue, depth: Int) -> Bool {
        guard depth <= 32, case .object(let schema) = node else { return false }
        guard (schema["type"] != nil && schema["type"] != .null)
            || (depth == 0 && schema["properties"] != nil) else { return false }
        if case .object(let children)? = schema["properties"],
           !children.values.allSatisfy({ canConstrain($0, depth: depth + 1) }) { return false }
        if let items = schema["items"], !canConstrain(items, depth: depth + 1) { return false }
        return true
    }

    /// Whether this model's `auto` calls are checked before the response starts.
    static func applies(modelType: String?, enabled: Bool = enabled) -> Bool {
        enabled && Inkling2PromptContract.applies(modelType: modelType)
    }
}
