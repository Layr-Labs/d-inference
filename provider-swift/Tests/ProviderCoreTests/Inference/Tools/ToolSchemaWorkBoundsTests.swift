import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The work tool-schema normalization may do for one request: every tool and
/// pass of a call draws on one node budget, a `type` list is charged member
/// by member and deduplicated in linear time, and `$ref` expansion enforces
/// its depth limit while it expands.
@Suite("Tool schema work bounds")
struct ToolSchemaWorkBoundsTests {
    private typealias JSON = MLXLMCommon.JSONValue
    private static let gptOSS = (model: "gpt-oss-20b", type: "gpt_oss")

    // MARK: - One budget per call, across tools and passes

    /// Parameters GPT-OSS renders differently from the repair (`x`, a type
    /// list), with `y`, which the render-type-free pass types as `integer`,
    /// beside `padding` typed tuple members: `padding + 7` nodes per pass.
    private static func paddedParameters(_ padding: Int) -> [String: Any] {
        [
            "type": "object",
            "properties": [
                "x": ["type": ["string", "integer"]],
                "y": ["anyOf": [["type": "integer"]]],
                "pad": ["type": "array", "prefixItems": Array(repeating: ["type": "string"], count: padding)],
            ],
        ]
    }

    /// Tools `f0`, `f1`, … with `parameters` (nil: none).
    private static func tools(_ parameters: [[String: Any]?]) throws -> [OpenAITool] {
        let specs = parameters.enumerated().map { index, parameters -> [String: Any] in
            var function: [String: Any] = ["name": "f\(index)"]
            function["parameters"] = parameters
            return ["type": "function", "function": function]
        }
        return try JSONDecoder().decode([OpenAITool].self, from: JSONSerialization.data(withJSONObject: specs))
    }

    /// Property `name` of a tool's `parameters`.
    private static func property(_ name: String, of parameters: JSON?) -> [String: JSON]? {
        guard case .object(let root)? = parameters, case .object(let properties)? = root["properties"],
            case .object(let property)? = properties[name]
        else { return nil }
        return property
    }

    /// Three tenths of the budget: one tool's two passes fit it, two tools'
    /// do not.
    private static let perTool = ToolSchemaNormalization.maxNormalizedNodes * 3 / 10

    @Test("GPT-OSS's render draws every tool and both passes from one budget")
    func gptOSSRenderSharesOneBudget() throws {
        let declared = try Self.tools(Array(repeating: Self.paddedParameters(Self.perTool), count: 2))
        // The request's tools as rendered so far; only their names matter here.
        let tools = try Self.tools([nil, nil])
        let rendered = try #require(GPTOSSToolSchemaRender.renderedTools(
            tools, declared: declared, modelId: Self.gptOSS.model, modelType: Self.gptOSS.type))
        #expect(GPTOSSToolSchemaRender.changesRender(
            tools, declared: declared, modelId: Self.gptOSS.model, modelType: Self.gptOSS.type))
        // The first tool renders without the repair's types: `x` keeps its
        // list and `y` takes the one type it declares.
        #expect(Self.property("x", of: rendered[0].function.parameters)?["type"]
            == .array([.string("string"), .string("integer")]))
        #expect(Self.property("y", of: rendered[0].function.parameters)?["type"] == .string("integer"))
        // The second fits each pass alone, as it did when every tool and
        // pass had an allowance of its own, but not what the first left.
        #expect(rendered[1] == tools[1])

        // One tool whose two passes together are past the budget changes
        // nothing, and the cache check agrees.
        let large = try Self.tools([Self.paddedParameters(Self.perTool * 2)])
        let alone = try Self.tools([nil])
        #expect(GPTOSSToolSchemaRender.renderedTools(
            alone, declared: large, modelId: Self.gptOSS.model, modelType: Self.gptOSS.type) == alone)
        #expect(!GPTOSSToolSchemaRender.changesRender(
            alone, declared: large, modelId: Self.gptOSS.model, modelType: Self.gptOSS.type))
    }

    @Test("GPT-OSS's served tools draw every tool from one budget")
    func gptOSSServedToolsShareOneBudget() throws {
        // Each tool alone fits; the third is past what the first two left.
        let declared = try Self.tools(Array(repeating: Self.paddedParameters(Self.perTool + 10_000), count: 3))
        let served = try #require(GPTOSSToolSchemaRender.servedTools(
            declared, modelId: Self.gptOSS.model, modelType: Self.gptOSS.type))
        for tool in served.prefix(2) {
            #expect(Self.property("y", of: tool.function.parameters)?["type"] == .string("integer"))
        }
        #expect(served[2] == declared[2])
    }

    @Test("the inbound repair shares one budget across the request's tools")
    func inboundRepairSharesOneBudget() throws {
        func body(tools count: Int) throws -> Data {
            let tools = (0..<count).map { index -> [String: Any] in
                ["type": "function", "function": ["name": "f\(index)", "parameters": Self.paddedParameters(Self.perTool)]]
            }
            return try JSONSerialization.data(withJSONObject: [
                "model": "m", "messages": [["role": "user", "content": "hi"]], "tools": tools,
            ] as [String: Any])
        }
        // Each tool alone fits; all of them are left as sent once together
        // they are past the budget.
        let three = try body(tools: 3)
        #expect(ToolSchemaNormalization.ensureParameterTypes(in: three) != three)
        let four = try body(tools: 4)
        #expect(ToolSchemaNormalization.ensureParameterTypes(in: four) == four)
    }

    private static func gemmaTool(_ parameters: [String: any Sendable]) -> [String: any Sendable] {
        ["type": "function", "function": ["name": "f", "description": "d", "parameters": parameters] as [String: any Sendable]]
    }

    private static func gemmaProperties(_ tool: [String: any Sendable]?) -> [String: any Sendable]? {
        let function = tool?["function"] as? [String: any Sendable]
        return (function?["parameters"] as? [String: any Sendable])?["properties"] as? [String: any Sendable]
    }

    @Test("Gemma's render passes are charged to the call's one budget")
    func gemmaRenderPassesShareOneBudget() {
        // Every property refers to one `anyOf` with a typeless member, so the
        // walk beside the declarations reads that `anyOf` once per property.
        func tool(properties: Int, members: Int) -> [String: any Sendable] {
            var refs: [String: any Sendable] = [:]
            for index in 0..<properties {
                refs["p\(index)"] = ["$ref": "#/$defs/u"] as [String: any Sendable]
            }
            let union: [any Sendable] = Array(repeating: [String: any Sendable](), count: members)
            return Self.gemmaTool([
                "type": "object", "properties": refs,
                "$defs": ["u": ["anyOf": union] as [String: any Sendable]] as [String: any Sendable],
            ])
        }
        let small = tool(properties: 4, members: 4)
        let normalized = Gemma4ToolSchemaEnforcement.normalizeToolSpecsReportingRenderType([small], declared: [small])
        #expect(normalized.changedRenderType)
        #expect((Self.gemmaProperties(normalized.tools.first)?["p0"] as? [String: any Sendable])?["type"] as? String == "")

        // A thousand properties times a thousand members is past the budget,
        // though the tool itself is about two thousand nodes.
        let large = tool(properties: 1_000, members: 1_000)
        let refused = Gemma4ToolSchemaEnforcement.normalizeToolSpecsReportingRenderType([large], declared: [large])
        #expect(!refused.changedRenderType)
        // Rendered as given: not even the repeat of the repair's types is kept.
        #expect((Self.gemmaProperties(refused.tools.first)?["p0"] as? [String: any Sendable])?["type"] == nil)
    }

    @Test("Gemma's render passes refuse a schema past the depth limit")
    func gemmaRenderPassesEnforceDepth() {
        func tool(depth: Int) -> [String: any Sendable] {
            var node: [String: any Sendable] = ["type": "string"]
            for _ in 0..<depth {
                node = ["type": "array", "items": node]
            }
            return Self.gemmaTool(["type": "object", "properties": ["deep": node, "plain": ["enum": ["a"]] as [String: any Sendable]]])
        }
        func plainType(_ depth: Int) -> String? {
            let normalized = Gemma4ToolSchemaEnforcement.normalizeToolSpecs([tool(depth: depth)])
            return (Self.gemmaProperties(normalized.first)?["plain"] as? [String: any Sendable])?["type"] as? String
        }
        // The deepest node sits `depth + 1` levels below the root.
        #expect(plainType(ToolSchemaNormalization.maxSchemaDepth - 1) == "string")
        #expect(plainType(ToolSchemaNormalization.maxSchemaDepth) == nil)
    }

    @Test("Gemma follows no reference longer than the reference bound")
    func gemmaSkipsLongReferences() {
        func changesRender(name: String) -> Bool {
            let tool = Self.gemmaTool([
                "type": "object", "properties": ["p": ["$ref": "#/$defs/\(name)"] as [String: any Sendable]],
                "$defs": [name: [String: any Sendable]()] as [String: any Sendable],
            ])
            return Gemma4ToolSchemaEnforcement.normalizeToolSpecsReportingRenderType([tool], declared: [tool])
                .changedRenderType
        }
        #expect(changesRender(name: "any"))
        #expect(!changesRender(name: String(repeating: "a", count: ToolSchemaNormalization.maxReferenceBytes)))
    }

    // MARK: - `type` lists

    @Test("each member of a type list is charged before the list is read")
    func typeListMembersAreCharged() throws {
        let schema: [String: Any] = ["type": "object", "properties": ["x": ["type": ["string", "integer", "null"]]]]
        // The root, `x` and the list's three members.
        var exact = ToolSchemaNormalization.NodeBudget(nodes: 5)
        _ = try ToolSchemaNormalization.injectDefaultTypes(schema, budget: &exact)
        #expect(exact.remaining == 0)
        var short = ToolSchemaNormalization.NodeBudget(nodes: 4)
        #expect(throws: ToolSchemaNormalization.NodeBudgetExceeded.self) {
            try ToolSchemaNormalization.injectDefaultTypes(schema, budget: &short)
        }
    }

    @Test("a body whose one type list is past the budget is left unchanged")
    func longTypeListLeavesBodyUnchanged() throws {
        func body(members: Int) throws -> Data {
            let list = (0..<members).map { "t\($0)" }
            return try JSONSerialization.data(withJSONObject: [
                "model": "m", "messages": [["role": "user", "content": "hi"]],
                "tools": [["type": "function", "function": [
                    "name": "f", "parameters": ["type": "object", "properties": ["x": ["type": list]]],
                ]]],
            ] as [String: Any])
        }
        // Two nodes and the list; each distinct member would become a union branch.
        let within = try body(members: ToolSchemaNormalization.maxNormalizedNodes - 2)
        let repaired = try #require(JSONSerialization.jsonObject(
            with: ToolSchemaNormalization.ensureParameterTypes(in: within)) as? [String: Any])
        let tools = try #require(repaired["tools"] as? [[String: Any]])
        let parameters = try #require((tools.first?["function"] as? [String: Any])?["parameters"] as? [String: Any])
        let x = try #require((parameters["properties"] as? [String: Any])?["x"] as? [String: Any])
        #expect((x["anyOf"] as? [Any])?.count == ToolSchemaNormalization.maxNormalizedNodes - 2)

        let past = try body(members: ToolSchemaNormalization.maxNormalizedNodes - 1)
        #expect(ToolSchemaNormalization.ensureParameterTypes(in: past) == past)
    }

    @Test("a type list's union keeps each concrete member once, in first-seen order")
    func typeListUnionIsDeduplicatedInOrder() throws {
        let schema: [String: Any] = [
            "type": "object",
            "properties": ["x": ["type": ["integer", "null", "string", "integer", "number", "string"]]],
        ]
        var budget = ToolSchemaNormalization.NodeBudget()
        let repaired = try #require(
            try ToolSchemaNormalization.injectDefaultTypes(schema, budget: &budget) as? [String: Any])
        let x = try #require((repaired["properties"] as? [String: Any])?["x"] as? [String: Any])
        let union = try #require(x["anyOf"] as? [[String: Any]])
        #expect(union.compactMap { $0["type"] as? String } == ["integer", "string", "number"])
        #expect(x["type"] as? String == "integer")
        #expect(x["nullable"] as? Bool == true)
    }

    // MARK: - `$ref` expansion depth

    /// `leaf` inside `levels` nested array schemas.
    private static func nested(_ levels: Int, around leaf: JSON) -> JSON {
        var node = leaf
        for _ in 0..<levels {
            node = .object(["type": .string("array"), "items": node])
        }
        return node
    }

    @Test("reference expansion refuses a result past its depth limit while it expands")
    func referenceExpansionEnforcesDepthWhileExpanding() throws {
        // Five definitions, each twenty levels deep and ending in a reference
        // to the next: a short chain of small targets that composes past the
        // limit. Before, only a later walk over the expanded result checked
        // its depth.
        var definitions: [String: JSON] = [:]
        for index in 0..<5 {
            let leaf: JSON = index == 4
                ? .object(["type": .string("string")])
                : .object(["$ref": .string("#/$defs/d\(index + 1)")])
            definitions["d\(index)"] = Self.nested(20, around: leaf)
        }
        let root: JSON = .object([
            "type": .string("object"),
            "properties": .object(["x": .object(["$ref": .string("#/$defs/d0")])]),
            "$defs": .object(definitions),
        ])
        var budget = QwenStrictToolSchema.maximumInlinedNodes
        #expect(throws: ToolConstraintSchemaError.unsupported("$ref expansion exceeds its bounds")) {
            try QwenStrictToolSchema.inlineReferences(root, budget: &budget)
        }
        // Refused at the depth limit, far inside the node budget.
        #expect(budget > QwenStrictToolSchema.maximumInlinedNodes - 100)
    }

    @Test("every nested schema and every reference counts toward the expansion depth")
    func referenceExpansionDepthBoundary() throws {
        // The root follows its reference to depth 1; the target's leaf is
        // `levels` deeper.
        func schema(levels: Int) -> JSON {
            .object([
                "$ref": .string("#/$defs/a"),
                "$defs": .object(["a": Self.nested(levels, around: .object(["type": .string("string")]))]),
            ])
        }
        var budget = QwenStrictToolSchema.maximumInlinedNodes
        let atLimit = try QwenStrictToolSchema.inlineReferences(
            schema(levels: QwenStrictToolSchema.maximumInlinedDepth - 1), budget: &budget)
        #expect(atLimit == Self.nested(
            QwenStrictToolSchema.maximumInlinedDepth - 1, around: .object(["type": .string("string")])))
        budget = QwenStrictToolSchema.maximumInlinedNodes
        #expect(throws: ToolConstraintSchemaError.self) {
            try QwenStrictToolSchema.inlineReferences(
                schema(levels: QwenStrictToolSchema.maximumInlinedDepth), budget: &budget)
        }
    }

    @Test("reference expansion refuses a pointer longer than the reference bound")
    func referenceExpansionRefusesLongPointers() throws {
        func schema(name: String) -> JSON {
            .object([
                "type": .string("object"),
                "properties": .object(["x": .object(["$ref": .string("#/$defs/\(name)")])]),
                "$defs": .object([name: .object(["type": .string("string")])]),
            ])
        }
        var budget = QwenStrictToolSchema.maximumInlinedNodes
        _ = try QwenStrictToolSchema.inlineReferences(schema(name: "a"), budget: &budget)
        budget = QwenStrictToolSchema.maximumInlinedNodes
        let long = String(repeating: "a", count: ToolSchemaNormalization.maxReferenceBytes)
        #expect(throws: ToolConstraintSchemaError.self) {
            try QwenStrictToolSchema.inlineReferences(schema(name: long), budget: &budget)
        }
    }
}
