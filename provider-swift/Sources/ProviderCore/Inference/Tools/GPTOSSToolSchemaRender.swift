// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer

/// GPT-OSS's Harmony template renders a tool schema as written: a `type` list
/// as `string | integer`, a `oneOf` as the union of its members and a node
/// without a type as `any`. The shared repair (`ToolSchemaNormalization`)
/// writes one type into each of those nodes, the first member's or `string`,
/// and the model then wrote strings for numbers, booleans and objects. GPT-OSS
/// renders each tool's parameters from the body's own declaration through the
/// repair without the types it invents (`injectDefaultTypes` with
/// `writesRenderTypes` false). A tool that this leaves as the repair leaves it
/// renders as before, so a body whose tools arrive already repaired renders
/// unchanged.
///
/// Every tool and both passes of one call draw on one
/// `ToolSchemaNormalization.NodeBudget`, tool by tool in declaration order; a
/// tool it no longer covers renders as the repair left it. `renderedTools` and
/// `changesRender` read the same tools in the same order, so they agree.
enum GPTOSSToolSchemaRender {
    static func applies(modelId: String?, modelType: String?) -> Bool {
        GPTOSSHarmonyTemplateFix.applies(to: .init(modelId: modelId, modelType: modelType))
    }

    /// The tools GPT-OSS renders: `tools`, each tool whose declaration in
    /// `declared` (by name, the first of a repeated name) the repair's render
    /// types change with that declaration's parameters without them. Other
    /// families, and every tool without such a declaration, keep `tools`.
    static func renderedTools(
        _ tools: [OpenAITool]?, declared: [OpenAITool]?, modelId: String?, modelType: String?
    ) -> [OpenAITool]? {
        guard applies(modelId: modelId, modelType: modelType), let tools, let declared else { return tools }
        let changed = parametersWithoutRenderTypes(declared, named: Set(tools.map(\.function.name)))
        guard !changed.isEmpty else { return tools }
        return tools.map { tool in
            guard let parameters = changed[tool.function.name] else { return tool }
            var copy = tool
            copy.function.parameters = parameters
            return copy
        }
    }

    /// Whether `renderedTools` changes any of `tools`. Declared tools are a
    /// superset of the rendered ones (tool choice only narrows them), so
    /// passing the request's tools never misses a changed prompt.
    static func changesRender(
        _ tools: [OpenAITool]?, declared: [OpenAITool]?, modelId: String?, modelType: String?
    ) -> Bool {
        guard applies(modelId: modelId, modelType: modelType), let tools, let declared else { return false }
        return !parametersWithoutRenderTypes(declared, named: Set(tools.map(\.function.name))).isEmpty
    }

    /// The tools GPT-OSS's served prompt shows for `declared` when nothing
    /// repaired them yet (the template utility): each tool's parameters
    /// through the repair without its render types, which equals the
    /// repair's own result wherever the served prompt keeps it. Other
    /// families, and each tool past the call's node budget, keep `declared`.
    static func servedTools(_ declared: [OpenAITool]?, modelId: String?, modelType: String?) -> [OpenAITool]? {
        guard applies(modelId: modelId, modelType: modelType), let declared else { return declared }
        var budget = ToolSchemaNormalization.NodeBudget()
        return declared.map { tool in
            guard !budget.isSpent, let root = parametersObject(tool),
                let parameters = repairedParameters(root, writesRenderTypes: false, budget: &budget)
            else { return tool }
            var copy = tool
            copy.function.parameters = parameters
            return copy
        }
    }

    /// For each declaration named in `names` (the first of a repeated name),
    /// in order until the call's node budget runs out, its parameters through
    /// the repair without its render types where that differs from the
    /// repair's own result, by tool name.
    private static func parametersWithoutRenderTypes(
        _ declared: [OpenAITool], named names: Set<String>
    ) -> [String: MLXLMCommon.JSONValue] {
        var budget = ToolSchemaNormalization.NodeBudget()
        var changed: [String: MLXLMCommon.JSONValue] = [:]
        var seen: Set<String> = []
        for declaration in declared where !budget.isSpent {
            let name = declaration.function.name
            guard names.contains(name), seen.insert(name).inserted,
                let root = parametersObject(declaration),
                let repaired = repairedParameters(root, writesRenderTypes: true, budget: &budget),
                let plain = repairedParameters(root, writesRenderTypes: false, budget: &budget),
                plain != repaired
            else { continue }
            changed[name] = plain
        }
        return changed
    }

    /// `root` through the repair, nil past `budget`'s nodes or depth.
    private static func repairedParameters(
        _ root: Any, writesRenderTypes: Bool, budget: inout ToolSchemaNormalization.NodeBudget
    ) -> MLXLMCommon.JSONValue? {
        (try? ToolSchemaNormalization.injectDefaultTypes(
            root, writesRenderTypes: writesRenderTypes, budget: &budget)).flatMap(jsonValue)
    }

    /// `declaration`'s parameters as Foundation JSON, nil when it has none or
    /// they are past the repair's byte bound.
    private static func parametersObject(_ declaration: OpenAITool) -> Any? {
        guard let parameters = declaration.function.parameters,
            let data = try? JSONEncoder().encode([parameters]),
            data.count <= ToolSchemaNormalization.maxNormalizationBytes,
            let node = (try? JSONSerialization.jsonObject(with: data)) as? [Any]
        else { return nil }
        return node.first
    }

    private static func jsonValue(_ node: Any) -> MLXLMCommon.JSONValue? {
        guard let data = try? JSONSerialization.data(withJSONObject: [node]) else { return nil }
        return (try? JSONDecoder().decode([MLXLMCommon.JSONValue].self, from: data))?.first
    }
}
