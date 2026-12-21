// Copyright © 2026 Eigen Labs.

import Foundation
import Jinja
import Testing
@testable import ProviderCore

/// Deterministic SplitMix64 source for the T5-FUZZ adversarial suites.
struct ToolCallFuzzRNG: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Seeded adversarial schema generator for Gemma 4's render invariants.
struct GemmaSchemaFactory {
    private var rng: ToolCallFuzzRNG

    init(seed: UInt64) { rng = ToolCallFuzzRNG(seed: seed) }

    mutating func integer(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &rng) }
    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &rng) < p }
    mutating func pick<T>(_ values: [T]) -> T { values[integer(0...(values.count - 1))] }

    static let names: [String] = [
        "a", "b", "count", "x-y", "é", "e\u{301}", "雪", "note", "items", "nested", "Key_1",
        "q\"k", "a\\b", "", " ",
    ]

    mutating func typeValue() -> any Sendable {
        switch integer(0...10) {
        case 0: return pick(["string", "integer", "number", "boolean", "object", "array", "null"])
        case 1: return "STRING"
        case 2: return pick(["Object", "Array", "unknown"])
        case 3: return ["string", "null"] as [any Sendable]
        case 4: return ["integer", "null"] as [any Sendable]
        case 5: return ["string", "integer"] as [any Sendable]
        case 6: return [42] as [any Sendable]
        case 7: return [42, "string"] as [any Sendable]
        case 8: return 7
        case 9: return true
        default: return [String]() as [any Sendable]
        }
    }

    mutating func junk(depth: Int) -> any Sendable {
        if depth >= 3 { return pick(["x", "5", 7, true, 2.5] as [any Sendable]) }
        switch integer(0...10) {
        case 0: return pick(["str", "", 7, -1, 2.5, true, false] as [any Sendable])
        case 1: return [String](repeating: "x", count: integer(0...3))
        case 2: return ["a", 1, true] as [any Sendable]
        case 3:
            let value: any Sendable = pick(["v", 1] as [any Sendable])
            return ["key": value] as [String: any Sendable]
        case 4:
            return ["type": typeValue(), "description": junk(depth: depth + 1)] as [String: any Sendable]
        case 5:
            return ["properties": ["p": junk(depth: depth + 1)] as [String: any Sendable]] as [String: any Sendable]
        case 6:
            return ["items": junk(depth: depth + 1)] as [String: any Sendable]
        case 7:
            let members: [any Sendable] = [pick(["a", 1] as [any Sendable]), ["k": "v"] as [String: any Sendable]]
            return ["enum": members] as [String: any Sendable]
        case 8: return 0.0
        case 9: return [String](repeating: "x", count: integer(0...3))
        default: return ["required": ["a"] as [any Sendable]] as [String: any Sendable]
        }
    }

    mutating func leaf() -> [String: any Sendable] {
        var node: [String: any Sendable] = [:]
        if chance(0.8) { node["type"] = typeValue() }
        if chance(0.3) { node["description"] = junk(depth: 2) }
        if chance(0.25) {
            let members: [any Sendable] = [
                pick(["a", "celsius"]), pick([1, 2.5, true] as [any Sendable]),
            ]
            node["enum"] = members
        }
        if chance(0.15) { node["const"] = pick(["x", 7, true] as [any Sendable]) }
        if chance(0.15) { node["nullable"] = pick([true, false, "yes"] as [any Sendable]) }
        if chance(0.2) {
            if chance(0.5) {
                node["required"] = [
                    "a", 1, true, ["nested": "junk"] as [String: any Sendable],
                ] as [any Sendable]
            } else {
                node["required"] = "a"
            }
        }
        if chance(0.15) {
            node["patternProperties"] = ["^x": [String: any Sendable]()] as [String: any Sendable]
        }
        if chance(0.15) {
            if chance(0.5) {
                node["additionalProperties"] = ["type": "string"] as [String: any Sendable]
            } else {
                node["additionalProperties"] = false
            }
        }
        if chance(0.1) { node["prefixItems"] = [[String: any Sendable]()] as [any Sendable] }
        return node
    }

    mutating func schema(depth: Int) -> any Sendable {
        if depth >= 4 || chance(0.2) { return leaf() }
        switch integer(0...11) {
        case 0:
            return leaf()
        case 1:
            var properties: [String: any Sendable] = [:]
            for _ in 0..<integer(1...3) {
                let name = pick(Self.names)
                if chance(0.7) {
                    properties[name] = schema(depth: depth + 1)
                } else {
                    properties[name] = junk(depth: depth + 1)
                }
            }
            var node: [String: any Sendable] = [
                "type": pick(["object", "Object", "OBJECT"]), "properties": properties,
            ]
            let keys = properties.keys.sorted()
            if !keys.isEmpty, chance(0.6) {
                var required: [any Sendable] = [keys[integer(0...(keys.count - 1))]]
                if chance(0.2) { required.append(7) }
                node["required"] = chance(0.8) ? required : "not-array"
            }
            if chance(0.2) { node["type"] = 42 }
            return node
        case 2:
            var node: [String: any Sendable] = ["type": "object"]
            if chance(0.7) { node["properties"] = junk(depth: depth + 1) }
            if chance(0.4) { node["required"] = junk(depth: depth + 1) }
            return node
        case 3:
            var node: [String: any Sendable] = ["type": "array"]
            switch integer(0...4) {
            case 0: node["items"] = schema(depth: depth + 1)
            case 1: node["items"] = junk(depth: depth + 1)
            case 2: node["items"] = [schema(depth: depth + 1), leaf()] as [any Sendable]
            case 3: node["items"] = chance(0.5)
            default: break
            }
            if chance(0.3) { node["prefixItems"] = [schema(depth: depth + 1)] as [any Sendable] }
            if chance(0.2) { node["minItems"] = integer(0...2) }
            return node
        case 4:
            let keyword = pick(["anyOf", "oneOf", "allOf"])
            var branches: [any Sendable] = []
            for _ in 0..<integer(1...3) {
                let member: any Sendable = chance(0.7)
                    ? schema(depth: depth + 1) : junk(depth: depth + 1)
                branches.append(member)
            }
            var node: [String: any Sendable] = [keyword: branches]
            if chance(0.4) { node["type"] = typeValue() }
            if chance(0.2) { node["description"] = junk(depth: depth + 1) }
            return node
        case 5:
            let name = pick(["Thing", "é", "e\u{301}", ""])
            let definition = schema(depth: depth + 1)
            var reference: [String: any Sendable] = ["$ref": "#/$defs/\(name)"]
            if chance(0.3) { reference["description"] = junk(depth: 2) }
            let propertyName = pick(Self.names.filter { !$0.isEmpty })
            return [
                "type": "object", "$defs": [name: definition] as [String: any Sendable],
                "properties": [propertyName: reference] as [String: any Sendable],
            ] as [String: any Sendable]
        case 6:
            if chance(0.5) { return true as any Sendable }
            return [String: any Sendable]()
        case 7:
            var node: [String: any Sendable] = ["type": "object"]
            let name = pick(Self.names)
            var inner: [String: any Sendable] = ["type": "string"]
            if chance(0.5) { inner["properties"] = [name: schema(depth: depth + 1)] as [String: any Sendable] }
            if chance(0.4) { inner["items"] = schema(depth: depth + 1) }
            node["properties"] = [name: inner] as [String: any Sendable]
            return node
        case 8:
            var node = schemaWithNestedItems(depth: depth + 1)
            if chance(0.3) { node["description"] = 99 }
            return node
        case 9:
            var node: [String: any Sendable] = ["type": "object"]
            node["properties"] = ["x": ["type": typeValue()] as [String: any Sendable]] as [String: any Sendable]
            node["required"] = ["x", "missing"] as [any Sendable]
            return node
        case 10:
            var node = leaf()
            node["type"] = typeValue()
            return node
        default:
            return leaf()
        }
    }

    mutating func schemaWithNestedItems(depth: Int) -> [String: any Sendable] {
        let innerType = typeValue()
        let inner: [String: any Sendable] = ["type": innerType]
        let itemType: any Sendable = chance(0.5) ? "object" : typeValue()
        let items: [String: any Sendable] = ["type": itemType, "items": inner]
        return [
            "type": "object",
            "properties": [
                "arr": ["type": "array", "items": items] as [String: any Sendable],
            ] as [String: any Sendable],
        ] as [String: any Sendable]
    }

    mutating func tool() -> [String: any Sendable] {
        var function: [String: any Sendable] = ["name": "f", "description": "d"]
        if chance(0.1) { function["name"] = 7 }
        if chance(0.1) { function["description"] = 42 }
        if chance(0.9) { function["parameters"] = schema(depth: 0) }
        var tool: [String: any Sendable] = ["type": "function", "function": function]
        if chance(0.05) { tool["type"] = 3 }
        return tool
    }
}

/// Property/fuzz suite over the native Gemma 4 tool-schema render invariants.
///
/// Seeded adversarial schemas (junk types, non-mapping properties, non-string
/// required entries, deep items/prefixItems/anyOf/$defs, unicode keys) are run
/// through `Gemma4TemplateFix.normalizeTools` and then rendered with the served
/// Gemma 4 template macros (copied verbatim in `ToolCallFuzzFixtures`). Every
/// normalized tool only needs to satisfy the template's documented render
/// invariants; the render must never throw.
@Suite("T5 fuzz: Gemma 4 tool schema render invariants")
struct ToolCallFuzzGemmaSchemaTests {
    private static let seed: UInt64 = 0x75F0_0A11

    private static func issues(_ tools: [[String: any Sendable]]) -> [String] {
        var out: [String] = []
        for (ti, tool) in tools.enumerated() {
            guard let function = tool["function"] as? [String: any Sendable] else {
                out.append("tools[\(ti)] has no function mapping")
                continue
            }
            if !(function["name"] is String) { out.append("tools[\(ti)].name is not String") }
            if !(function["description"] is String) { out.append("tools[\(ti)].description is not String") }
            guard let parameters = function["parameters"] else { continue }
            guard let mapping = parameters as? [String: any Sendable], !mapping.isEmpty else {
                out.append("tools[\(ti)].parameters is not a non-empty mapping")
                continue
            }
            if !(mapping["type"] is String) { out.append("tools[\(ti)].parameters.type is not String") }
            checkNode(mapping, path: "tools[\(ti)].parameters", out: &out)
        }
        return out
    }

    private static func checkNode(_ node: [String: any Sendable], path: String, out: inout [String]) {
        if let type = node["type"], !(type is String) {
            let stringSequence = (type as? [any Sendable])?.allSatisfy { $0 is String } ?? false
            if !stringSequence {
                out.append("\(path).type is not String or [String]: \(type)")
            }
        }
        if let description = node["description"], !(description is String) {
            out.append("\(path).description is not String: \(description)")
        }
        if let required = node["required"] {
            guard let members = required as? [any Sendable], members.allSatisfy({ $0 is String }) else {
                out.append("\(path).required is not an array of Strings: \(required)")
                if let properties = node["properties"] as? [String: any Sendable] {
                    for (name, value) in properties {
                        guard let child = value as? [String: any Sendable] else {
                            out.append("\(path).properties.\(name) is not a mapping")
                            continue
                        }
                        checkNode(child, path: "\(path).properties.\(name)", out: &out)
                    }
                }
                if let items = node["items"] as? [String: any Sendable] {
                    checkNode(items, path: "\(path).items", out: &out)
                }
                return
            }
        }
        if let properties = node["properties"] {
            guard let mapping = properties as? [String: any Sendable] else {
                out.append("\(path).properties is not a mapping")
                return
            }
            for (name, value) in mapping {
                guard let child = value as? [String: any Sendable] else {
                    out.append("\(path).properties.\(name) is not a mapping: \(value)")
                    continue
                }
                if !(child["type"] is String) {
                    out.append("\(path).properties.\(name).type is not String: \(String(describing: child["type"]))")
                }
                checkNode(child, path: "\(path).properties.\(name)", out: &out)
            }
        }
        if let type = node["type"] as? String, type.uppercased() == "OBJECT",
           !(node["properties"] is [String: any Sendable]) {
            out.append("\(path) is OBJECT without mapping properties")
        }
        if let items = node["items"] as? [String: any Sendable] {
            checkNode(items, path: "\(path).items", out: &out)
        }
    }

    @Test func seededSchemasNormalizeAndRenderOnTheServedTemplate() throws {
        var factory = GemmaSchemaFactory(seed: Self.seed)
        let template = try Template(
            ToolCallFuzzFixtures.gemmaServedTemplate, with: .init(lstripBlocks: true, trimBlocks: true))
        for iteration in 1...200 {
            var raw: [[String: any Sendable]] = []
            for _ in 0..<factory.integer(1...2) { raw.append(factory.tool()) }
            let declared: [[String: any Sendable]]? = factory.chance(0.5) ? raw : nil
            let normalized = Gemma4TemplateFix.normalizeTools(raw, declared: declared)
            let violations = Self.issues(normalized)
            if !violations.isEmpty {
                Issue.record("seed \(Self.seed) iteration \(iteration): \(violations.prefix(4))")
                continue
            }
            let context: [String: Jinja.Value] = ["tools": .array(try normalized.map { try Jinja.Value(any: $0) })]
            do {
                _ = try template.render(context)
            } catch {
                Issue.record("seed \(Self.seed) iteration \(iteration): served template threw \(error)")
            }
        }
    }

    /// Schema-boundary case: past the shared normalizer's 100k-node budget a
    /// non-string `items.type` must still be coerced, or the served template's
    /// `item_value | map('upper')` branch throws.
    @Test func nodeBudgetExhaustionStillRepairsMappingItemsType() throws {
        let emptyMembers = Array(
            repeating: [String: any Sendable](), count: ToolSchemaNormalization.maxNormalizedNodes)
        let params: [String: any Sendable] = [
            "type": "object",
            "properties": [
                "pad": ["type": "string", "anyOf": emptyMembers as [any Sendable]] as [String: any Sendable],
                "arr": [
                    "type": "array",
                    "items": ["type": [42, "string"] as [any Sendable]] as [String: any Sendable],
                ] as [String: any Sendable],
            ] as [String: any Sendable],
            "required": ["arr", 7] as [any Sendable],
        ]
        let raw: [[String: any Sendable]] = [[
            "type": "function",
            "function": [
                "name": "f", "description": "d", "parameters": params,
            ] as [String: any Sendable],
        ]]
        let normalized = Gemma4TemplateFix.normalizeTools(raw)
        let issues = Self.issues(normalized)
        let ceiling: Comment = "H55 (0.11.1): the shared node budget leaves malformed required and items.type unnormalized"
        // Keep unrelated render invariant violations visible on the same tool.
        let unexpected = issues.filter {
            !$0.hasPrefix("tools[0].parameters.required is not an array of Strings:")
                && !$0.hasPrefix("tools[0].parameters.properties.arr.items.type is not String or [String]:")
        }
        #expect(unexpected.isEmpty)
        withKnownIssue(ceiling) {
            #expect(issues.isEmpty, "\(issues.prefix(3))")
        }
        let function = try #require(normalized.first?["function"] as? [String: any Sendable])
        let root = try #require(function["parameters"] as? [String: any Sendable])
        let properties = try #require(root["properties"] as? [String: any Sendable])
        let array = try #require(properties["arr"] as? [String: any Sendable])
        let items = try #require(array["items"] as? [String: any Sendable])
        withKnownIssue(ceiling) {
            #expect(items["type"] is String, "items.type was \(String(describing: items["type"]))")
        }
        let template = try Template(
            ToolCallFuzzFixtures.gemmaServedTemplate, with: .init(lstripBlocks: true, trimBlocks: true))
        let context: [String: Jinja.Value] = ["tools": .array(try normalized.map { try Jinja.Value(any: $0) })]
        try withKnownIssue(ceiling) {
            _ = try template.render(context)
        } matching: { issue in
            guard let error = issue.error as? JinjaError, case .runtime("upper filter requires string") = error else {
                return false
            }
            return true
        }
    }

    /// The render oracle catches the un-repaired shape: an `items` mapping
    /// with a non-string `type` throws in the served template.
    @Test func unnormalizedJunkItemsTypeThrowsOnServedTemplate() throws {
        let bad: [[String: any Sendable]] = [[
            "type": "function",
            "function": [
                "name": "f", "description": "d",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "arr": [
                            "type": "array",
                            "items": ["type": [7, "string"] as [any Sendable]] as [String: any Sendable],
                        ] as [String: any Sendable],
                    ] as [String: any Sendable],
                ] as [String: any Sendable],
            ] as [String: any Sendable],
        ]]
        let template = try Template(
            ToolCallFuzzFixtures.gemmaServedTemplate, with: .init(lstripBlocks: true, trimBlocks: true))
        let context: [String: Jinja.Value] = ["tools": .array(try bad.map { try Jinja.Value(any: $0) })]
        #expect(throws: (any Error).self) { _ = try template.render(context) }
    }
}
