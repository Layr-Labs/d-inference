// Copyright © 2026 Eigen Labs.
import Foundation
import Testing
@testable import ProviderCore

/// Regression tests for Gemma 4 schema render invariants after the shared
/// normalizer's node budget is exhausted.
///
/// `ToolSchemaNormalization.injectDefaultTypes` returns the original schema
/// unchanged once `maxNormalizedNodes` is spent, so `Gemma4ToolSchemaEnforcement`
/// is the final guard. Its `items` recursion repaired nested properties but did
/// not ensure the `items` node itself had a String `type`. The served Gemma
/// template renders `item_value | map('upper') | list` when `items.type` is not
/// a string (Gemma4ServedTemplateRenderTests.swift:70-75), which errors for an
/// integer `type` instead of rendering the tool declaration.
@Suite("Gemma4 tool schema enforcement: items type after the node budget")
struct Gemma4ToolSchemaEnforcementItemsTests {
    private func tool(parameters: (any Sendable)?) -> [String: any Sendable] {
        var function: [String: any Sendable] = [
            "name": "f", "description": "d",
        ]
        if let parameters {
            function["parameters"] = parameters
        }
        return ["type": "function", "function": function]
    }

    private func params(of tool: [String: any Sendable]?) -> [String: any Sendable]? {
        (tool?["function"] as? [String: any Sendable])?["parameters"]
            as? [String: any Sendable]
    }

    @Test func oversizedSchemaStillGivesMappingItemsAStringType() throws {
        // A schema past the shared normalizer's node budget is returned as
        // sent; the Gemma pass still has to make every mapping `items.type` a
        // String before the template's `map('upper')` branch sees it.
        let big: [String: any Sendable] = [
            "type": "string",
            "anyOf": Array(repeating: [String: any Sendable](),
                           count: ToolSchemaNormalization.maxNormalizedNodes) as [any Sendable],
        ]
        let nums: [String: any Sendable] = [
            "type": "array",
            "items": ["type": 7] as [String: any Sendable],
        ]
        let parameters: [String: any Sendable] = [
            "type": "object",
            "properties": ["big": big, "nums": nums] as [String: any Sendable],
        ]
        let out = Gemma4TemplateFix.normalizeTools([tool(parameters: parameters)])
        let root = try #require(params(of: out.first))
        let properties = try #require(root["properties"] as? [String: any Sendable])
        let array = try #require(properties["nums"] as? [String: any Sendable])
        let items = try #require(array["items"] as? [String: any Sendable])
        withKnownIssue("H55 (0.11.1): exhausting the shared node budget leaves the original numeric items.type") {
            #expect(items["type"] as? String == "string")
        }
    }
}
