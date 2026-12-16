// Copyright © 2026 Eigen Labs.
//
// Byte-level JSON automaton for `response_format` content. It plugs into
// FlintNativeProtocolBoundary's content phase: reasoning stays unconstrained,
// and once `</think>` closes (or the model answers directly) the visible
// content must be one JSON value of the compiled grammar. The grammar and
// lexer are family-neutral: constrained Qwen answers reuse them through
// JSONAnswerConstraint with their own forbidden markup.

import Foundation
import MLXLMCommon

/// Up to `ToolConstraintSchemaCompiler.maxProperties` declared properties.
struct FlintJSONPropertySet: Hashable, Sendable {
    static let capacity = 128
    private var low: UInt64 = 0
    private var high: UInt64 = 0

    func contains(_ index: Int) -> Bool {
        index < 64 ? low & (1 << UInt64(index)) != 0 : high & (1 << UInt64(index - 64)) != 0
    }

    mutating func insert(_ index: Int) {
        if index < 64 { low |= 1 << UInt64(index) } else { high |= 1 << UInt64(index - 64) }
    }

    func isSuperset(of other: Self) -> Bool { low & other.low == other.low && high & other.high == other.high }

    func inserting(_ index: Int) -> Self {
        var copy = self
        copy.insert(index)
        return copy
    }
}

/// Immutable per-request grammar compiled from the shared fail-closed schema
/// subset. Objects with declared properties admit exactly those keys, each at
/// most once and in any order (additional keys are never generated, as in
/// strict structured-output engines); objects without declared properties and
/// `json_object` admit arbitrary JSON members.
/// `DARKBLOOM_FLINT_SURROGATE_PAIRS`: Flint's JSON string grammar admits a
/// `\uXXXX` escape exactly as `JSONDecoder` reads one. A high surrogate
/// (`\uD800`-`\uDBFF`) must be followed at once by its low surrogate
/// (`\uDC00`-`\uDFFF`), and a low surrogate alone is not admitted. Before, any
/// four hex digits were, so a lone surrogate escape (which `JSON.parse`
/// keeps) made `JSONDecoder` refuse the answer: a 422 on a `json_schema`
/// answer the grammar itself produced (TESTAUDIT D7-S2). Off (`0`, `false`,
/// `no`, `off`): any `\uXXXX`, as before. Read once per process; the
/// LaunchAgent forwards it; each grammar keeps the setting it was built with
/// (`FlintJSONGrammar.pairsSurrogates`).
enum FlintJSONSurrogatePairs {
    static let environmentKey = "DARKBLOOM_FLINT_SURROGATE_PAIRS"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }
}

struct FlintJSONGrammar: Sendable {
    /// `.union`: one branch per first byte (`Shape`), chosen by the value's
    /// first byte; only node-by-node widening builds one.
    enum Kind: Sendable { case any, object, array, string, integer, number, literal, union }

    struct Property: Sendable {
        let name: [UInt8]
        let node: Int32
    }

    struct Node: Sendable {
        var kind: Kind
        /// `.literal`: every finite spelling. Otherwise the nullable `null`.
        var literals: Int32?
        var properties: [Property] = []
        var required = FlintJSONPropertySet()
        var openMembers = false
        var items: Int32 = 0
        var minItems = 0
        var maxItems: Int?
        /// `.union`: the branches, at most one per first byte.
        var branches: [Int32] = []
        /// `.object` merged from union branches: the key sets the branches
        /// allow and require. A key is admitted only while some branch allows
        /// every key seen with it; the object closes only where one branch's
        /// required keys are all present. Empty: `required` alone.
        var alternatives: [Alternative] = []
    }

    struct Alternative: Sendable {
        var allowed = FlintJSONPropertySet()
        var required = FlintJSONPropertySet()
    }

    static let anyValue: Int32 = 0
    static let anyObject: Int32 = 1
    static let anyArray: Int32 = 2
    static let anyLiterals: Int32 = 0
    static let nullLiteral: Int32 = 1

    private(set) var nodes: [Node] = [
        Node(kind: .any), Node(kind: .object, openMembers: true), Node(kind: .array, items: FlintJSONGrammar.anyValue),
    ]
    /// Each set is sorted bytewise, so the spellings sharing a prefix form one
    /// contiguous range and a state needs only that range and the depth.
    private(set) var literalSets: [[[UInt8]]] = [
        ["false", "null", "true"].map { Array($0.utf8) }, [Array("null".utf8)],
    ]
    private(set) var root = FlintJSONGrammar.anyObject
    /// Spellings the answer can never contain, and the family that owns them.
    private let forbiddenMarkup: [[UInt8]]
    private let family: String
    /// `FlintJSONSurrogatePairs`, fixed when the grammar is built; tests set it.
    var pairsSurrogates = FlintJSONSurrogatePairs.enabled

    /// `nil` is `json_object`: any JSON object. The family's protocol markup
    /// stays impossible in the answer, so enum values containing it are refused.
    init(schema: ToolValueSchema?, forbidding markup: [[UInt8]], family: String) throws {
        forbiddenMarkup = markup
        self.family = family
        if let schema { root = try add(schema) }
    }

    private mutating func add(_ schema: ToolValueSchema) throws -> Int32 {
        let nullable: Int32? = schema.nullable ? Self.nullLiteral : nil
        let node: Node
        switch schema {
        case .object(let properties, let allowsAdditional, _):
            guard properties.count <= FlintJSONPropertySet.capacity else {
                throw ToolConstraintSchemaError.unsupported(
                    "response_format objects allow at most \(FlintJSONPropertySet.capacity) properties")
            }
            var object = Node(kind: .object, literals: nullable, openMembers: properties.isEmpty && allowsAdditional)
            for (index, property) in properties.enumerated() {
                object.properties.append(.init(name: Array(property.name.utf8), node: try add(property.schema)))
                if property.required { object.required.insert(index) }
            }
            node = object
        case .array(let items, let minItems, let maxItems, _):
            node = Node(kind: .array, literals: nullable, items: try add(items), minItems: minItems, maxItems: maxItems)
        case .string(let values, let isNullable):
            if let values {
                node = try literal(values.map(Self.spelling), nullable: isNullable)
            } else {
                node = Node(kind: .string, literals: nullable)
            }
        case .boolean(let values, let isNullable):
            node = try literal((values ?? [false, true]).map { Array(String($0).utf8) }, nullable: isNullable)
        case .integer(let values, let isNullable):
            if let values {
                node = try literal(values.map { Array(String($0).utf8) }, nullable: isNullable)
            } else {
                node = Node(kind: .integer, literals: nullable)
            }
        case .number(let values, _):
            guard values == nil else {
                throw ToolConstraintSchemaError.unsupported("response_format number enums are unsupported")
            }
            node = Node(kind: .number, literals: nullable)
        case .null:
            node = Node(kind: .literal, literals: Self.nullLiteral)
        }
        nodes.append(node)
        return Int32(nodes.count - 1)
    }

    private mutating func literal(_ spellings: [[UInt8]], nullable: Bool) throws -> Node {
        let set = Array(Set(spellings + (nullable ? [Array("null".utf8)] : []))).sorted {
            $0.lexicographicallyPrecedes($1)
        }
        guard !set.isEmpty else { throw ToolConstraintSchemaError.invalid("response_format enum admits no value") }
        // Protocol markup stays impossible in content, so such a value could
        // never be generated. Refuse it instead of dead-ending the sampler.
        for spelling in set where forbiddenMarkup.contains(where: { Self.contains(spelling, $0) }) {
            throw ToolConstraintSchemaError.unsupported(
                "response_format enum values cannot contain \(family) protocol markup")
        }
        literalSets.append(set)
        return Node(kind: .literal, literals: Int32(literalSets.count - 1))
    }

    /// Minimal JSON escaping; the decoded string is exactly `value`.
    static func spelling(_ value: String) -> [UInt8] {
        var bytes: [UInt8] = [34]
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: bytes += [92, 34]
            case 0x5C: bytes += [92, 92]
            case 0x0A: bytes += [92, 110]
            case 0x0D: bytes += [92, 114]
            case 0x09: bytes += [92, 116]
            case 0x08: bytes += [92, 98]
            case 0x0C: bytes += [92, 102]
            case 0..<0x20: bytes += Array(String(format: "\\u%04x", scalar.value).utf8)
            default: bytes += Array(String(scalar).utf8)
            }
        }
        bytes.append(34)
        return bytes
    }

    private static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard needle.count <= haystack.count else { return false }
        return (0...(haystack.count - needle.count)).contains { haystack[$0..<($0 + needle.count)].elementsEqual(needle) }
    }
}

// MARK: - Node-by-node widening

extension FlintJSONGrammar {
    /// A JSON schema read node by node into what this grammar spells, as a
    /// superset: every instance the schema admits (with objects closed to
    /// their declared keys, as everywhere in this grammar) is admitted. What a
    /// node cannot spell widens that node only: value assertions (`pattern`,
    /// `format`, lengths, bounds, `multipleOf`) are dropped and the type kept;
    /// `anyOf`/`oneOf` is the union of its branches, merged to one branch per
    /// first byte (objects into one object holding every branch's keys whose
    /// keys stay within one branch's and close with that branch's required
    /// keys, `Node.alternatives`; arrays into one array of the union of their
    /// items); `allOf` merges its object branches; a declared key is
    /// any name a JSON string spells without an escape (non-ASCII, dots and
    /// spaces included); `const`/`enum` strings are their spellings, numbers
    /// any number; a node nothing else describes, or one past the depth or
    /// work bound, is any JSON value. An object with a key it cannot spell, or
    /// one requiring a key it does not declare, admits any members.
    indirect enum Shape {
        struct Member {
            let name: String
            let shape: Shape
        }

        /// One union branch's keys: those it allows and those it requires.
        struct Alternative {
            let keys: Set<String>
            let required: Set<String>
        }

        case any
        /// Any members.
        case openObject
        /// Exactly the declared keys, each at most once, the required ones
        /// present; with `alternatives`, the keys of one of them.
        case object(members: [Member], required: Set<String>, alternatives: [Alternative])
        case array(items: Shape, minItems: Int, maxItems: Int?)
        case string
        case strings([String])
        case integer
        case number
        case booleans([Bool])
        case null
        /// At most one member per first byte (`FlintJSONGrammar.union`).
        case union([Shape])

        var isAny: Bool { if case .any = self { true } else { false } }
        var isNull: Bool { if case .null = self { true } else { false } }
    }

    /// Reads schemas into `Shape`s; local `$ref`s resolve through
    /// `definitions` (`#/$defs/NAME`, `#/definitions/NAME`).
    struct Widening {
        static let maximumDepth = 32
        static let maximumReferences = 8
        static let maximumWork = 16_384

        let definitions: [String: MLXLMCommon.JSONValue]
        private(set) var work = 0

        init(definitions: [String: MLXLMCommon.JSONValue]) { self.definitions = definitions }

        /// The definitions a root schema declares, by local reference.
        static func definitions(of root: [String: MLXLMCommon.JSONValue]) -> [String: MLXLMCommon.JSONValue] {
            var definitions: [String: MLXLMCommon.JSONValue] = [:]
            for container in ["$defs", "definitions"] {
                guard case .object(let entries)? = root[container] else { continue }
                for (name, definition) in entries { definitions["#/\(container)/\(name)"] = definition }
            }
            return definitions
        }

        mutating func shape(_ schema: MLXLMCommon.JSONValue, depth: Int = 0, references: Int = 0) -> Shape {
            work += 1
            guard depth <= Self.maximumDepth, work <= Self.maximumWork,
                  case .object(let node) = schema else { return .any }
            if let reference = node["$ref"] {
                guard case .string(let target) = reference, references < Self.maximumReferences,
                      let definition = definitions[target] else { return .any }
                return shape(definition, depth: depth + 1, references: references + 1)
            }
            var base: Shape?
            if let constant = node["const"] {
                base = Self.constant(constant)
            } else if case .array(let values)? = node["enum"], !values.isEmpty {
                base = FlintJSONGrammar.union(values.map(Self.constant))
            } else if let type = node["type"] {
                let names: [String]
                switch type {
                case .string(let name): names = [name]
                case .array(let entries): names = entries.compactMap { if case .string(let name) = $0 { name } else { nil } }
                default: names = []
                }
                base = names.isEmpty ? nil : FlintJSONGrammar.union(names.map { typed($0, node, depth: depth, references: references) })
            } else if node["properties"] != nil {
                base = typed("object", node, depth: depth, references: references)
            } else if node["items"] != nil || node["prefixItems"] != nil {
                base = typed("array", node, depth: depth, references: references)
            }
            if let shape = base, node["nullable"] == .bool(true) { base = FlintJSONGrammar.union([shape, .null]) }
            var composed: Shape?
            for keyword in ["anyOf", "oneOf"] where composed == nil {
                guard case .array(let branches)? = node[keyword], !branches.isEmpty else { continue }
                composed = FlintJSONGrammar.union(branches.map { shape($0, depth: depth + 1, references: references) })
            }
            if composed == nil, case .array(let branches)? = node["allOf"], !branches.isEmpty {
                composed = Self.intersection(branches.map { shape($0, depth: depth + 1, references: references) })
            }
            switch (base, composed) {
            case (nil, nil): return .any
            case (let shape?, nil), (nil, let shape?): return shape
            case (let base?, let composed?): return Self.combined(base, composed)
            }
        }

        private mutating func typed(_ type: String, _ node: [String: MLXLMCommon.JSONValue], depth: Int,
                                    references: Int) -> Shape {
            switch type {
            case "string": return .string
            // An integer stays integral at every depth; a root the parser
            // reads as an integer is also held to integral text
            // (`QwenStrictToolSchema.widened`).
            case "integer": return .integer
            case "number": return .number
            case "boolean": return .booleans([false, true])
            case "null": return .null
            case "object":
                guard case .object(let properties)? = node["properties"], !properties.isEmpty,
                      properties.count <= FlintJSONPropertySet.capacity else { return .openObject }
                var members: [Shape.Member] = []
                for (name, schema) in properties.sorted(by: { $0.key < $1.key }) where schema != .bool(false) {
                    guard Self.spellable(name) else { return .openObject }
                    members.append(.init(name: name, shape: shape(schema, depth: depth + 1, references: references)))
                }
                var required = Set<String>()
                if case .array(let names)? = node["required"] {
                    for case .string(let name) in names { required.insert(name) }
                }
                guard required.isSubset(of: Set(members.map(\.name))) else { return .openObject }
                return .object(members: members, required: required, alternatives: [])
            case "array":
                var items: [Shape] = []
                switch node["items"] {
                case .array(let tuple)?:
                    items += tuple.map { shape($0, depth: depth + 1, references: references) }
                    if let extra = node["additionalItems"], extra != .bool(false) {
                        items.append(shape(extra, depth: depth + 1, references: references))
                    } else if node["additionalItems"] == nil {
                        items.append(.any)
                    }
                case .some(.bool(false)): break
                case let schema?:
                    items.append(shape(schema, depth: depth + 1, references: references))
                case nil:
                    if node["prefixItems"] == nil { items.append(.any) }
                }
                if case .array(let prefix)? = node["prefixItems"] {
                    items += prefix.map { shape($0, depth: depth + 1, references: references) }
                    if node["items"] == nil { items.append(.any) }
                }
                let bound = ToolConstraintSchemaCompiler.maxArrayItems
                var minItems = Self.integer(node["minItems"]).map { $0 <= bound ? max(0, $0) : 0 } ?? 0
                let maxItems = Self.integer(node["maxItems"]).flatMap { $0 <= bound && $0 >= 0 ? $0 : nil }
                if let maxItems, minItems > maxItems { minItems = 0 }
                // An array that admits no item is empty.
                let itemShape = items.isEmpty ? Shape.any : FlintJSONGrammar.union(items)
                return .array(items: itemShape, minItems: minItems, maxItems: items.isEmpty ? 0 : maxItems)
            default:
                return .any
            }
        }

        /// A key spelled without an escape, so no escape can alias it.
        static func spellable(_ name: String) -> Bool {
            let bytes = Array(name.utf8)
            return !bytes.isEmpty && bytes.count <= 256 && !bytes.contains { $0 == 34 || $0 == 92 || $0 < 0x20 }
        }

        static func constant(_ value: MLXLMCommon.JSONValue) -> Shape {
            switch value {
            case .string(let text): .strings([text])
            case .bool(let flag): .booleans([flag])
            case .null: .null
            // A JSON number equals another spelling of it (`2` and `2.0`).
            case .int, .double: .number
            case .array, .object: .any
            }
        }

        private static func integer(_ value: MLXLMCommon.JSONValue?) -> Int? {
            switch value {
            case .int(let number)?: number
            case .double(let number)? where number.rounded() == number && abs(number) < 1e9: Int(number)
            default: nil
            }
        }

        /// `allOf`: its object branches' keys together, every branch's
        /// required keys; otherwise its first branch that says anything.
        private static func intersection(_ branches: [Shape]) -> Shape? {
            let telling = branches.filter {
                if case .any = $0 { return false }
                if case .openObject = $0 { return false }
                return true
            }
            guard let first = telling.first else { return nil }
            var members: [Shape.Member] = []
            var required = Set<String>()
            for branch in telling {
                guard case .object(let branchMembers, let branchRequired, _) = branch else { return first }
                for member in branchMembers {
                    if let index = members.firstIndex(where: { $0.name == member.name }) {
                        members[index] = .init(name: member.name,
                                               shape: FlintJSONGrammar.union([members[index].shape, member.shape]))
                    } else {
                        members.append(member)
                    }
                }
                required.formUnion(branchRequired)
            }
            return .object(members: members, required: required, alternatives: [])
        }

        /// A node with its own description and a composition beside it: an
        /// object that declares keys takes the composition's keys too
        /// (required: its own); an open object or no description is the
        /// composition; any other description is kept.
        private static func combined(_ base: Shape, _ composed: Shape) -> Shape {
            switch (base, composed) {
            case (.any, _), (.openObject, .object):
                return composed
            case (.object(let members, let required, _), .object(let more, let moreRequired, let alternatives)):
                var all = members
                for member in more {
                    if let index = all.firstIndex(where: { $0.name == member.name }) {
                        all[index] = .init(name: member.name, shape: FlintJSONGrammar.union([all[index].shape, member.shape]))
                    } else {
                        all.append(member)
                    }
                }
                // Its own keys stay allowed and its required keys required
                // beside each branch of the composition.
                let own = Set(members.map(\.name))
                let branches = alternatives.isEmpty
                    ? [Shape.Alternative(keys: Set(more.map(\.name)), required: moreRequired)] : alternatives
                return .object(members: all, required: required, alternatives: branches.map {
                    .init(keys: $0.keys.union(own), required: $0.required.union(required))
                })
            default:
                return base
            }
        }
    }

    /// `shapes` admitted together, at most one member per first byte:
    /// objects merge (every key, the keys all require), arrays merge (the
    /// union of their items, the loosest bounds), strings are free if any is,
    /// numbers are numbers if any is. Any member that admits anything makes
    /// the union admit anything.
    static func union(_ shapes: [Shape]) -> Shape {
        var flat: [Shape] = []
        func collect(_ shape: Shape) {
            if case .union(let members) = shape { members.forEach(collect) } else { flat.append(shape) }
        }
        shapes.forEach(collect)
        guard !flat.isEmpty, !flat.contains(where: \.isAny) else { return .any }
        var object: Shape?
        var array: Shape?
        var string: Shape?
        var number: Shape?
        var booleans: [Bool] = []
        var null = false
        for shape in flat {
            switch shape {
            case .any, .union: break
            case .openObject:
                object = .openObject
            case .object(let members, let required, let alternatives):
                switch object {
                case nil:
                    object = shape
                case .object(let existing, let existingRequired, let existingAlternatives)?:
                    var all = existing
                    for member in members {
                        if let index = all.firstIndex(where: { $0.name == member.name }) {
                            all[index] = .init(name: member.name, shape: union([all[index].shape, member.shape]))
                        } else {
                            all.append(member)
                        }
                    }
                    // Each branch keeps its own keys and required keys.
                    func branches(_ members: [Shape.Member], _ required: Set<String>,
                                  _ alternatives: [Shape.Alternative]) -> [Shape.Alternative] {
                        alternatives.isEmpty ? [.init(keys: Set(members.map(\.name)), required: required)] : alternatives
                    }
                    object = .object(members: all, required: existingRequired.intersection(required),
                                     alternatives: branches(existing, existingRequired, existingAlternatives)
                                         + branches(members, required, alternatives))
                default:
                    break
                }
            case .array(let items, let minItems, let maxItems):
                if case .array(let existing, let existingMin, let existingMax)? = array {
                    let bound = existingMax.flatMap { first in maxItems.map { max(first, $0) } }
                    array = .array(items: union([existing, items]), minItems: min(existingMin, minItems), maxItems: bound)
                } else {
                    array = shape
                }
            case .string:
                string = .string
            case .strings(let values):
                if case .strings(let existing)? = string {
                    string = .strings(existing + values.filter { !existing.contains($0) })
                } else if string == nil {
                    string = shape
                }
            case .integer:
                if number == nil { number = .integer }
            case .number:
                number = .number
            case .booleans(let values):
                booleans += values.filter { !booleans.contains($0) }
            case .null:
                null = true
            }
        }
        var members = [object, array, string, number].compactMap { $0 }
        if !booleans.isEmpty { members.append(.booleans(booleans)) }
        if null { members.append(.null) }
        return members.count == 1 ? members[0] : .union(members)
    }

    /// The grammar of a widened schema. A string value spelling the family's
    /// markup cannot be written, so such an enum value is dropped (a free
    /// string if none is left).
    init(shape: Shape, forbidding markup: [[UInt8]], family: String) throws {
        forbiddenMarkup = markup
        self.family = family
        root = try addShape(shape, nullable: false)
    }

    static let maximumWidenedNodes = 4_096

    private mutating func addShape(_ shape: Shape, nullable: Bool) throws -> Int32 {
        guard nodes.count < Self.maximumWidenedNodes else {
            throw ToolConstraintSchemaError.unsupported("a widened schema outgrows the grammar")
        }
        let null: Int32? = nullable ? Self.nullLiteral : nil
        let node: Node
        switch shape {
        case .any:
            return Self.anyValue
        case .openObject:
            node = Node(kind: .object, literals: null, openMembers: true)
        case .object(let members, let required, let alternatives):
            guard members.count <= FlintJSONPropertySet.capacity else {
                throw ToolConstraintSchemaError.unsupported("a widened object outgrows the grammar")
            }
            var object = Node(kind: .object, literals: null)
            for (index, member) in members.enumerated() {
                // A key spelling the family's markup could never be written.
                guard !forbiddenMarkup.contains(where: { Self.contains(Array(member.name.utf8), $0) }) else {
                    throw ToolConstraintSchemaError.unsupported("a declared key cannot contain \(family) markup")
                }
                object.properties.append(.init(name: Array(member.name.utf8), node: try addShape(member.shape, nullable: false)))
                if required.contains(member.name) { object.required.insert(index) }
            }
            for alternative in alternatives {
                var branch = Alternative()
                for (index, member) in members.enumerated() {
                    if alternative.keys.contains(member.name) { branch.allowed.insert(index) }
                    if alternative.required.contains(member.name) { branch.required.insert(index) }
                }
                object.alternatives.append(branch)
            }
            node = object
        case .array(let items, let minItems, let maxItems):
            node = Node(kind: .array, literals: null, items: try addShape(items, nullable: false),
                        minItems: minItems, maxItems: maxItems)
        case .string:
            node = Node(kind: .string, literals: null)
        case .strings(let values):
            let spellings = values.map(Self.spelling).filter { spelling in
                !forbiddenMarkup.contains { Self.contains(spelling, $0) }
            }
            node = spellings.isEmpty ? Node(kind: .string, literals: null)
                : widenedLiterals(spellings + (nullable ? [Array("null".utf8)] : []))
        case .integer:
            node = Node(kind: .integer, literals: null)
        case .number:
            node = Node(kind: .number, literals: null)
        case .booleans(let values):
            node = widenedLiterals(values.map { Array(String($0).utf8) } + (nullable ? [Array("null".utf8)] : []))
        case .null:
            node = Node(kind: .literal, literals: Self.nullLiteral)
        case .union(let members):
            let others = members.filter { !$0.isNull }
            if others.count == 1, members.count == 2 { return try addShape(others[0], nullable: true) }
            var union = Node(kind: .union)
            for member in members { union.branches.append(try addShape(member, nullable: false)) }
            node = union
        }
        nodes.append(node)
        return Int32(nodes.count - 1)
    }

    private mutating func widenedLiterals(_ spellings: [[UInt8]]) -> Node {
        literalSets.append(Array(Set(spellings)).sorted { $0.lexicographicallyPrecedes($1) })
        return Node(kind: .literal, literals: Int32(literalSets.count - 1))
    }
}

/// Canonical, hashable JSON parse position. Free string bodies collapse to one
/// state per container path; numbers, nesting and declared keys are bounded.
struct FlintJSONState: Hashable {
    struct Frame: Hashable {
        let node: Int32
        /// Arrays: items started, saturated where bounds no longer distinguish.
        var count: Int32 = 0
        /// Objects: declared properties already present.
        var seen = FlintJSONPropertySet()
    }

    enum StringEscape: Hashable {
        case none, backslash, hex(Int8)
        /// `\uD` read (`FlintJSONSurrogatePairs`): the next digit decides:
        /// 0-7 an ordinary escape, 8-B a high surrogate, C-F a lone low one.
        case hexD
        /// A high surrogate's last digits; its low surrogate follows.
        case highHex(Int8)
        /// The low surrogate a high one needs: `\`, `u`, `D`, then C-F, then
        /// two hex digits.
        case lowBackslash, lowU, lowD, lowDigit, lowHex(Int8)
        /// `FlintJSONState.exactUnicode`: a multi-byte UTF-8 scalar's remaining
        /// continuation bytes; the next byte must lie in `low...high`.
        case utf8(remaining: Int8, low: UInt8, high: UInt8)
    }
    enum NumberPart: Hashable { case sign, zero, integer, dot, fraction, exponentMark, exponentSign, exponent }

    enum Lexer: Hashable {
        case value(Int32)
        case literal(set: Int32, lower: Int32, upper: Int32, depth: Int32)
        case string(key: Bool, escape: StringEscape)
        case key([UInt8])
        case number(integer: Bool, part: NumberPart, digits: Int8)
        case objectOpen, objectNext, arrayOpen, afterValue
        case colon(Int32)
    }

    static let maximumDepth = 64
    /// Every accepted integer stays exact in JSON decoders' Double fallback.
    static let maximumIntegerDigits = 15
    /// With these bounds every accepted number is finite.
    static let maximumNumberDigits = 32
    static let maximumExponentDigits = 2

    private(set) var stack: [Frame] = []
    private(set) var lexer: Lexer

    init(grammar: FlintJSONGrammar) { lexer = .value(grammar.root) }

    /// Free string bodies accept every byte except quote, backslash and C0
    /// controls; the boundary additionally rejects protocol marker spellings.
    var inStringBody: Bool {
        if case .string(_, .none) = lexer { return true }
        return false
    }

    /// One complete root value, optionally followed by JSON whitespace.
    func isComplete(_ grammar: FlintJSONGrammar) -> Bool {
        guard stack.isEmpty else { return false }
        switch lexer {
        case .afterValue: return true
        case .literal(let set, let lower, _, let depth):
            return grammar.literalSets[Int(set)][Int(lower)].count == Int(depth)
        case .number(_, let part, _): return [.zero, .integer, .fraction, .exponent].contains(part)
        default: return false
        }
    }

    mutating func consume(_ byte: UInt8, grammar: FlintJSONGrammar) -> Bool {
        switch lexer {
        case .value(let node):
            return Self.whitespace(byte) || startValue(byte, node: node, grammar: grammar)
        case .literal(let set, let lower, let upper, let depth):
            let spellings = grammar.literalSets[Int(set)]
            // Sorted: the one spelling ending here, if any, precedes the rest.
            let complete = spellings[Int(lower)].count == Int(depth)
            let continuing = (Int(lower) + (complete ? 1 : 0))..<Int(upper)
            if let first = continuing.first(where: { spellings[$0][Int(depth)] == byte }) {
                let end = continuing[first...].firstIndex { spellings[$0][Int(depth)] != byte } ?? continuing.upperBound
                setLiteral(set, first, end, Int(depth) + 1, grammar: grammar)
                return true
            }
            // Integer literals are not self-delimiting; the next byte ends them.
            guard complete else { return false }
            lexer = .afterValue
            return consume(byte, grammar: grammar)
        case .string(let key, let escape):
            return consumeString(byte, key: key, escape: escape, pairs: grammar.pairsSurrogates)
        case .key(let prefix):
            return consumeKey(byte, prefix: prefix, grammar: grammar)
        case .number(let integer, let part, let digits):
            return consumeNumber(byte, integer: integer, part: part, digits: digits, grammar: grammar)
        case .objectOpen, .objectNext:
            if Self.whitespace(byte) { return true }
            guard let frame = stack.last else { return false }
            let node = grammar.nodes[Int(frame.node)]
            if byte == 34 {
                if node.openMembers {
                    lexer = .string(key: true, escape: .none)
                    return true
                }
                guard Self.hasUnseenProperty(frame, node) else { return false }
                lexer = .key([])
                return true
            }
            guard byte == 125, lexer == .objectOpen else { return false }
            return closeObject(grammar)
        case .colon(let node):
            if Self.whitespace(byte) { return true }
            guard byte == 58 else { return false }
            lexer = .value(node)
            return true
        case .arrayOpen:
            if Self.whitespace(byte) { return true }
            guard let frame = stack.last else { return false }
            let node = grammar.nodes[Int(frame.node)]
            if byte == 93 { return closeArray(grammar) }
            guard node.maxItems != 0 else { return false }
            startItem(node)
            return startValue(byte, node: node.items, grammar: grammar)
        case .afterValue:
            if Self.whitespace(byte) { return true }
            guard let frame = stack.last else { return false }
            let node = grammar.nodes[Int(frame.node)]
            if node.kind == .object {
                if byte == 125 { return closeObject(grammar) }
                guard byte == 44, node.openMembers || Self.hasUnseenProperty(frame, node) else { return false }
                lexer = .objectNext
                return true
            }
            if byte == 93 { return closeArray(grammar) }
            guard byte == 44, node.maxItems.map({ Int(frame.count) < $0 }) ?? true else { return false }
            startItem(node)
            lexer = .value(node.items)
            return true
        }
    }

    private mutating func startValue(_ byte: UInt8, node index: Int32, grammar: FlintJSONGrammar) -> Bool {
        let node = grammar.nodes[Int(index)]
        if node.kind == .union {
            // Branches start with distinct bytes, so at most one accepts.
            for branch in node.branches {
                var attempt = self
                if attempt.startValue(byte, node: branch, grammar: grammar) {
                    self = attempt
                    return true
                }
            }
            return false
        }
        if node.kind == .any {
            switch byte {
            case 123: return push(FlintJSONGrammar.anyObject, lexer: .objectOpen)
            case 91: return push(FlintJSONGrammar.anyArray, lexer: .arrayOpen)
            case 34: lexer = .string(key: false, escape: .none); return true
            case 45, 48...57: return startNumber(byte, integer: false)
            default: return startLiteral(FlintJSONGrammar.anyLiterals, byte, grammar: grammar)
            }
        }
        if let literals = node.literals, node.kind == .literal || byte == 110 {
            return startLiteral(literals, byte, grammar: grammar)
        }
        switch (node.kind, byte) {
        case (.object, 123): return push(index, lexer: .objectOpen)
        case (.array, 91): return push(index, lexer: .arrayOpen)
        case (.string, 34): lexer = .string(key: false, escape: .none); return true
        case (.integer, _): return startNumber(byte, integer: true)
        case (.number, _): return startNumber(byte, integer: false)
        default: return false
        }
    }

    private mutating func push(_ node: Int32, lexer next: Lexer) -> Bool {
        guard stack.count < Self.maximumDepth else { return false }
        stack.append(Frame(node: node))
        lexer = next
        return true
    }

    private mutating func startItem(_ node: FlintJSONGrammar.Node) {
        // Only the larger bound distinguishes counts; saturating there keeps
        // unbounded arrays at one state per container path.
        let saturation = Int32(node.maxItems ?? node.minItems)
        if stack[stack.count - 1].count < saturation { stack[stack.count - 1].count += 1 }
    }

    private mutating func closeObject(_ grammar: FlintJSONGrammar) -> Bool {
        guard let frame = stack.last else { return false }
        let node = grammar.nodes[Int(frame.node)]
        if node.alternatives.isEmpty {
            guard frame.seen.isSuperset(of: node.required) else { return false }
        } else {
            guard node.alternatives.contains(where: { frame.seen.isSuperset(of: $0.required) }) else { return false }
        }
        stack.removeLast()
        lexer = .afterValue
        return true
    }

    private mutating func closeArray(_ grammar: FlintJSONGrammar) -> Bool {
        guard let frame = stack.last, Int(frame.count) >= grammar.nodes[Int(frame.node)].minItems else { return false }
        stack.removeLast()
        lexer = .afterValue
        return true
    }

    private mutating func startLiteral(_ set: Int32, _ byte: UInt8, grammar: FlintJSONGrammar) -> Bool {
        let spellings = grammar.literalSets[Int(set)]
        guard let first = spellings.firstIndex(where: { $0[0] == byte }) else { return false }
        let end = spellings[first...].firstIndex { $0[0] != byte } ?? spellings.count
        setLiteral(set, first, end, 1, grammar: grammar)
        return true
    }

    private mutating func setLiteral(_ set: Int32, _ lower: Int, _ upper: Int, _ depth: Int,
                                     grammar: FlintJSONGrammar) {
        let unique = upper - lower == 1 && grammar.literalSets[Int(set)][lower].count == depth
        lexer = unique ? .afterValue
            : .literal(set: set, lower: Int32(lower), upper: Int32(upper), depth: Int32(depth))
    }

    private mutating func startNumber(_ byte: UInt8, integer: Bool) -> Bool {
        switch byte {
        case 45: lexer = .number(integer: integer, part: .sign, digits: 0)
        case 48: lexer = .number(integer: integer, part: .zero, digits: 1)
        case 49...57: lexer = .number(integer: integer, part: .integer, digits: 1)
        default: return false
        }
        return true
    }

    private mutating func consumeNumber(_ byte: UInt8, integer: Bool, part: NumberPart, digits: Int8,
                                        grammar: FlintJSONGrammar) -> Bool {
        let digit = (48...57).contains(byte)
        let integerLimit = integer ? Self.maximumIntegerDigits : Self.maximumNumberDigits
        func next(_ part: NumberPart, _ digits: Int8) -> Bool {
            lexer = .number(integer: integer, part: part, digits: digits)
            return true
        }
        switch part {
        case .sign:
            if byte == 48 { return next(.zero, 1) }
            return digit && next(.integer, 1)
        case .dot:
            return digit && next(.fraction, 1)
        case .exponentMark:
            if byte == 43 || byte == 45 { return next(.exponentSign, 0) }
            return digit && next(.exponent, 1)
        case .exponentSign:
            return digit && next(.exponent, 1)
        case .zero, .integer, .fraction, .exponent:
            let limit = part == .exponent ? Self.maximumExponentDigits
                : part == .fraction ? Self.maximumNumberDigits : integerLimit
            if digit {
                guard part != .zero, Int(digits) < limit else { return false }
                return next(part, digits + 1)
            }
            if !integer, byte == 46, part == .zero || part == .integer { return next(.dot, 0) }
            if !integer, byte == 69 || byte == 101, part != .exponent { return next(.exponentMark, 0) }
            lexer = .afterValue
            return consume(byte, grammar: grammar)
        }
    }

    private mutating func consumeString(_ byte: UInt8, key: Bool, escape: StringEscape, pairs: Bool) -> Bool {
        func hex(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
        }
        switch escape {
        case .none:
            if byte == 34 {
                // Free keys occur only in objects without declared properties,
                // whose members are arbitrary JSON values.
                lexer = key ? .colon(FlintJSONGrammar.anyValue) : .afterValue
                return true
            }
            if byte == 92 { lexer = .string(key: key, escape: .backslash) }
            if byte < 0x20 { return false }
            if byte < 0x80 || !ToolConstraintValidation.exactUnicode { return true }
            switch byte {
            case 0xC2...0xDF: lexer = .string(key: key, escape: .utf8(remaining: 1, low: 0x80, high: 0xBF))
            case 0xE0: lexer = .string(key: key, escape: .utf8(remaining: 2, low: 0xA0, high: 0xBF))
            case 0xE1...0xEC, 0xEE...0xEF: lexer = .string(key: key, escape: .utf8(remaining: 2, low: 0x80, high: 0xBF))
            case 0xED: lexer = .string(key: key, escape: .utf8(remaining: 2, low: 0x80, high: 0x9F))
            case 0xF0: lexer = .string(key: key, escape: .utf8(remaining: 3, low: 0x90, high: 0xBF))
            case 0xF1...0xF3: lexer = .string(key: key, escape: .utf8(remaining: 3, low: 0x80, high: 0xBF))
            case 0xF4: lexer = .string(key: key, escape: .utf8(remaining: 3, low: 0x80, high: 0x8F))
            default: return false
            }
            return true
        case .utf8(let remaining, let low, let high):
            guard byte >= low, byte <= high else { return false }
            lexer = remaining == 1
                ? .string(key: key, escape: .none)
                : .string(key: key, escape: .utf8(remaining: remaining - 1, low: 0x80, high: 0xBF))
            return true
        case .backslash:
            if byte == 117 { lexer = .string(key: key, escape: .hex(4)); return true }
            guard [34, 92, 47, 98, 102, 110, 114, 116].contains(byte) else { return false }
            lexer = .string(key: key, escape: .none)
            return true
        case .hex(let remaining):
            guard hex(byte) else { return false }
            if pairs, remaining == 4, byte == 68 || byte == 100 {
                lexer = .string(key: key, escape: .hexD)
                return true
            }
            lexer = .string(key: key, escape: remaining == 1 ? .none : .hex(remaining - 1))
            return true
        case .hexD:
            switch byte {
            case 48...55: lexer = .string(key: key, escape: .hex(2))
            case 56, 57, 65, 66, 97, 98: lexer = .string(key: key, escape: .highHex(2))
            default: return false  // a low surrogate alone, or not a hex digit
            }
            return true
        case .highHex(let remaining):
            guard hex(byte) else { return false }
            lexer = .string(key: key, escape: remaining == 1 ? .lowBackslash : .highHex(remaining - 1))
            return true
        case .lowBackslash:
            guard byte == 92 else { return false }
            lexer = .string(key: key, escape: .lowU)
            return true
        case .lowU:
            guard byte == 117 else { return false }
            lexer = .string(key: key, escape: .lowD)
            return true
        case .lowD:
            guard byte == 68 || byte == 100 else { return false }
            lexer = .string(key: key, escape: .lowDigit)
            return true
        case .lowDigit:
            guard (67...70).contains(byte) || (99...102).contains(byte) else { return false }
            lexer = .string(key: key, escape: .lowHex(2))
            return true
        case .lowHex(let remaining):
            guard hex(byte) else { return false }
            lexer = .string(key: key, escape: remaining == 1 ? .none : .lowHex(remaining - 1))
            return true
        }
    }

    /// Declared names match `^[a-zA-Z0-9_-]{1,64}$`, so a key never needs an
    /// escape that could alias a declared name or hide a duplicate.
    private mutating func consumeKey(_ byte: UInt8, prefix: [UInt8], grammar: FlintJSONGrammar) -> Bool {
        guard let frame = stack.last else { return false }
        let properties = grammar.nodes[Int(frame.node)].properties
        let node = grammar.nodes[Int(frame.node)]
        if byte == 34 {
            guard let index = properties.indices.first(where: {
                Self.admits($0, frame, node) && properties[$0].name == prefix
            }) else { return false }
            stack[stack.count - 1].seen.insert(index)
            lexer = .colon(properties[index].node)
            return true
        }
        let extended = prefix + [byte]
        guard properties.indices.contains(where: {
            Self.admits($0, frame, node) && properties[$0].name.starts(with: extended)
        }) else { return false }
        lexer = .key(extended)
        return true
    }

    private static func hasUnseenProperty(_ frame: Frame, _ node: FlintJSONGrammar.Node) -> Bool {
        node.properties.indices.contains { admits($0, frame, node) }
    }

    /// Property `index` is unseen, and some branch allows it beside the keys
    /// already seen (`FlintJSONGrammar.Node.alternatives`).
    private static func admits(_ index: Int, _ frame: Frame, _ node: FlintJSONGrammar.Node) -> Bool {
        guard !frame.seen.contains(index) else { return false }
        guard !node.alternatives.isEmpty else { return true }
        let seen = frame.seen.inserting(index)
        return node.alternatives.contains { $0.allowed.isSuperset(of: seen) }
    }

    static func whitespace(_ byte: UInt8) -> Bool { byte == 32 || byte == 10 || byte == 13 || byte == 9 }
}

extension FlintNativeProtocolBoundary {
    /// Content phases of a response-format request use the JSON automaton.
    /// The opening thought stays optional; protocol marker spellings stay
    /// impossible inside JSON strings, so no call frame or channel switch can
    /// appear in the answer.
    mutating func consumeJSONContent(_ byte: UInt8, grammar: FlintJSONGrammar) -> Bool {
        if phase == .initial {
            if !marker.isEmpty || byte == 60 {
                marker.append(byte)
                guard Self.think.starts(with: marker) else { return false }
                if marker == Self.think {
                    marker = []
                    phase = .reasoning
                }
                return true
            }
            if FlintJSONState.whitespace(byte) { return true }
            phase = .content
            json = FlintJSONState(grammar: grammar)
        }
        marker.append(byte)
        while !marker.isEmpty && !Self.protocolMarkers.contains(where: { $0.starts(with: marker) }) {
            marker.removeFirst()
        }
        guard !Self.protocolMarkers.contains(marker) else { return false }
        return json?.consume(byte, grammar: grammar) == true
    }

    func jsonContentComplete(_ grammar: FlintJSONGrammar) -> Bool {
        phase == .content && json?.isComplete(grammar) == true
    }

    /// Structural JSON positions admit few bytes; searching the byte-ordered
    /// vocabulary prunes whole token ranges at their first rejected byte.
    func searchesByteOrderedVocabulary(_ rules: Rules) -> Bool {
        rules.json != nil && (phase == .initial || phase == .content)
    }
}
