// Copyright © 2026 Eigen Labs.
//
// Byte-level NFA for the exact Gemma tool-call language rendered by the
// pinned production template. Registry template bytes are never replaced.

import Foundation

struct GemmaByteNFA {
    struct Edge {
        let range: ClosedRange<UInt8>
        let destination: Int
    }
    struct Node {
        var epsilon: [Int] = []
        var edges: [Edge] = []
        var permissiveStringLoop = false
    }

    var nodes: [Node]
    let start: Int
    let accepting: Set<Int>
    let minBytesToAccept: [Int]
}

struct GemmaByteNFABuilder {
    struct Fragment {
        let start: Int
        let end: Int
    }

    /// The most states a tool grammar may have. `value` and `members` check it
    /// before building, so an oversized grammar stops within one value of the
    /// limit instead of being built in full.
    static let maxStates = 100_000
    static let stateLimitError = ToolConstraintSchemaError.unsupported(
        "compiled tool grammar exceeds the \(maxStates)-state safety limit")

    /// The most properties one path through a tool's parameters may hold: those
    /// of an object one behind the other, and those of a nested object behind
    /// the property that holds it. A list's or a reference's copies lie side by
    /// side and count once.
    static let maxPathProperties = 768
    static let pathLimitError = ToolConstraintSchemaError.unsupported(
        "tool parameters nest more than \(maxPathProperties) properties")

    var nodes: [GemmaByteNFA.Node] = []
    private var pathProperties = 0
    /// A list without `maxItems` repeats its last written item after a comma
    /// instead of holding `maxArrayItems` copies (`forced`).
    var repeatsOpenLists = false
    /// Free text in the alphabet of `GemmaGrammarText` off (`forced`).
    var narrowsText = false
    private struct MemberKey: Hashable {
        let scope: Int
        let index: Int
        let emitted: Bool
    }
    private struct PropertyKey: Hashable {
        let scope: Int
        let index: Int
    }
    private var memberMemo: [MemberKey: Fragment] = [:]
    private var propertyMemo: [PropertyKey: Fragment] = [:]
    private var nextMemberScope = 0

    mutating func node() -> Int {
        nodes.append(.init())
        return nodes.count - 1
    }

    mutating func epsilon(_ from: Int, _ to: Int) {
        nodes[from].epsilon.append(to)
    }

    mutating func edge(
        _ from: Int,
        _ range: ClosedRange<UInt8>,
        _ to: Int
    ) {
        nodes[from].edges.append(.init(range: range, destination: to))
    }

    mutating func literal(_ text: String) -> Fragment {
        literal(Array(text.utf8))
    }

    mutating func literal(_ bytes: [UInt8]) -> Fragment {
        let start = node()
        var current = start
        for byte in bytes {
            let next = node()
            edge(current, byte ... byte, next)
            current = next
        }
        return .init(start: start, end: current)
    }

    mutating func sequence(_ fragments: [Fragment]) -> Fragment {
        guard let first = fragments.first else {
            let empty = node()
            return .init(start: empty, end: empty)
        }
        for pair in zip(fragments, fragments.dropFirst()) {
            epsilon(pair.0.end, pair.1.start)
        }
        return .init(start: first.start, end: fragments.last!.end)
    }

    mutating func alternate(_ fragments: [Fragment]) -> Fragment {
        let start = node()
        let end = node()
        for fragment in fragments {
            epsilon(start, fragment.start)
            epsilon(fragment.end, end)
        }
        return .init(start: start, end: end)
    }

    mutating func optional(_ fragment: Fragment) -> Fragment {
        let start = node()
        let end = node()
        epsilon(start, end)
        epsilon(start, fragment.start)
        epsilon(fragment.end, end)
        return .init(start: start, end: end)
    }

    mutating func zeroOrMore(
        ranges: [ClosedRange<UInt8>],
        permissiveStringLoop: Bool = false
    ) -> Fragment {
        let start = node()
        let end = node()
        nodes[start].permissiveStringLoop = permissiveStringLoop
        epsilon(start, end)
        for range in ranges { edge(start, range, start) }
        return .init(start: start, end: end)
    }

    mutating func oneOrMore(ranges: [ClosedRange<UInt8>]) -> Fragment {
        let start = node()
        let loop = node()
        let end = node()
        for range in ranges {
            edge(start, range, loop)
            edge(loop, range, loop)
        }
        epsilon(loop, end)
        return .init(start: start, end: end)
    }

    mutating func one(ranges: [ClosedRange<UInt8>]) -> Fragment {
        let start = node()
        let end = node()
        for range in ranges { edge(start, range, end) }
        return .init(start: start, end: end)
    }

    mutating func value(_ schema: ToolValueSchema) throws -> Fragment {
        try requireStateBudget()
        let core: Fragment
        switch schema {
        case .object(let properties, _, _):
            core = sequence([
                literal("{"),
                try objectMembers(properties),
                literal("}"),
            ])
        case .array(let items, let minItems, nil, _) where repeatsOpenLists:
            core = try openList(items: items, minItems: minItems)
        case .array(let items, let minItems, let maxItems, _):
            let upper = maxItems ?? ToolConstraintSchemaCompiler.maxArrayItems
            core = try array(items: items, minItems: minItems, maxItems: upper)
        case .string(let values, _):
            if let values {
                core = alternate(try values.map { try gemmaString($0) })
            } else {
                let content = utf8StringContent()
                core = sequence([
                    literal("<|\"|>"), content, literal("<|\"|>"),
                ])
            }
        case .formatted(let format, _):
            core = sequence([
                literal("<|\"|>"), automaton(format.automaton), literal("<|\"|>"),
            ])
        case .boundedInteger(let minimum, let maximum, _):
            core = automaton(ToolStringFormatAutomaton.gemmaIntegers(minimum: minimum, maximum: maximum))
        case .boolean(let values, _):
            core = alternate((values ?? [false, true]).map {
                literal($0 ? "true" : "false")
            })
        case .integer(let values, _):
            if let values {
                core = alternate(values.map { literal(String($0)) })
            } else {
                core = integer()
            }
        case .number(let values, _):
            if let values {
                core = alternate(values.map { literal(Self.numberString($0)) })
            } else {
                core = number()
            }
        case .null:
            return literal("null")
        }
        if schema.nullable {
            return alternate([core, literal("null")])
        }
        return core
    }

    mutating func topLevelArguments(_ schema: ToolValueSchema) throws -> Fragment {
        guard case .object(let properties, _, let nullable) = schema, !nullable else {
            throw ToolConstraintSchemaError.unsupported(
                "function parameters must be a non-null object")
        }
        return try objectMembers(properties)
    }

    private mutating func objectMembers(
        _ properties: [ToolValueSchema.Property]
    ) throws -> Fragment {
        let scope = nextMemberScope
        nextMemberScope += 1
        return try members(
            properties, scope: scope, index: 0, emitted: false)
    }

    private mutating func members(
        _ properties: [ToolValueSchema.Property],
        scope: Int,
        index: Int,
        emitted: Bool
    ) throws -> Fragment {
        let key = MemberKey(scope: scope, index: index, emitted: emitted)
        if let cached = memberMemo[key] { return cached }
        try requireStateBudget()
        let result = Fragment(start: node(), end: node())
        memberMemo[key] = result
        guard index < properties.count else {
            epsilon(result.start, result.end)
            return result
        }
        pathProperties += 1
        defer { pathProperties -= 1 }
        guard pathProperties <= Self.maxPathProperties else { throw Self.pathLimitError }
        // The comma is built before the member so its edge points to a later
        // state; the reverse-order distance pass needs a sweep per backward edge.
        let comma = emitted ? literal(",") : nil
        let member = try emittedMember(properties, scope: scope, index: index)
        let include = comma.map { sequence([$0, member]) } ?? member
        epsilon(result.start, include.start)
        epsilon(include.end, result.end)
        if properties[index].required {
            return result
        }
        let skip = try members(
            properties, scope: scope, index: index + 1, emitted: emitted)
        epsilon(result.start, skip.start)
        epsilon(skip.end, result.end)
        return result
    }

    /// `name:value` and the members after it, built once per property and
    /// entered from both emitted states (after a comma or not). A copy per
    /// state would repeat a nested optional object once per path to it,
    /// doubling at every level, which the schema's grammar cost does not
    /// charge. Sharing is exact: every member list of a scope ends where the
    /// object closes, so the tail may exit into either state's end.
    private mutating func emittedMember(
        _ properties: [ToolValueSchema.Property],
        scope: Int,
        index: Int
    ) throws -> Fragment {
        let key = PropertyKey(scope: scope, index: index)
        if let cached = propertyMemo[key] { return cached }
        let property = properties[index]
        let member = sequence([
            literal(property.name),
            literal(":"),
            try value(property.schema),
            try members(properties, scope: scope, index: index + 1, emitted: true),
        ])
        propertyMemo[key] = member
        return member
    }

    private func requireStateBudget() throws {
        guard nodes.count <= Self.maxStates else { throw Self.stateLimitError }
    }

    private mutating func gemmaString(_ value: String) throws -> Fragment {
        guard !GemmaGrammarText.structuralMarkers.contains(where: value.contains) else {
            throw ToolConstraintSchemaError.unsupported(
                "string enum/const contains a Gemma parser delimiter")
        }
        return sequence([
            literal("<|\"|>"), literal(value), literal("<|\"|>"),
        ])
    }

    /// `automaton`'s states and transitions as written; its accepting
    /// states end the fragment. Its bytes never include `<`, so no marker.
    private mutating func automaton(_ automaton: ToolStringFormatAutomaton) -> Fragment {
        let base = nodes.count
        for _ in 0 ..< automaton.stateCount { _ = node() }
        let end = node()
        for (state, transitions) in automaton.transitions.enumerated() {
            for transition in transitions { edge(base + state, transition.range, base + Int(transition.target)) }
            if automaton.accepting[state] { epsilon(base + state, end) }
        }
        return .init(start: base + Int(ToolStringFormatAutomaton.start), end: end)
    }

    private mutating func integer() -> Fragment {
        let sign = optional(literal("-"))
        let zero = literal("0")
        let nonzero = sequence([
            one(ranges: [0x31 ... 0x39]),
            boundedRepetition(
                ranges: [0x30 ... 0x39], minimum: 0, maximum: 17),
        ])
        return sequence([sign, alternate([zero, nonzero])])
    }

    private mutating func number() -> Fragment {
        let sign = optional(literal("-"))
        let integral = alternate([
            literal("0"),
            sequence([
                one(ranges: [0x31 ... 0x39]),
                boundedRepetition(
                    ranges: [0x30 ... 0x39], minimum: 0, maximum: 17),
            ]),
        ])
        let fraction = optional(sequence([
            literal("."),
            boundedRepetition(
                ranges: [0x30 ... 0x39], minimum: 1, maximum: 18),
        ]))
        return sequence([sign, integral, fraction])
    }

    private mutating func array(
        items: ToolValueSchema,
        minItems: Int,
        maxItems: Int
    ) throws -> Fragment {
        let start = literal("[")
        let close = literal("]")
        let end = node()
        var current = start.end
        if minItems == 0 { epsilon(current, close.start) }
        for index in 0 ..< maxItems {
            if index > 0 {
                let comma = literal(",")
                epsilon(current, comma.start)
                current = comma.end
            }
            let item = try value(items)
            epsilon(current, item.start)
            current = item.end
            if index + 1 >= minItems { epsilon(current, close.start) }
        }
        epsilon(close.end, end)
        return .init(start: start.start, end: end)
    }

    /// At least `minItems` items and no upper bound, as a list without
    /// `maxItems` is declared: the last item written out repeats after a comma.
    private mutating func openList(items: ToolValueSchema, minItems: Int) throws -> Fragment {
        let start = literal("[")
        var item = try value(items)
        epsilon(start.end, item.start)
        for _ in 0 ..< max(minItems - 1, 0) {
            let comma = literal(",")
            epsilon(item.end, comma.start)
            item = try value(items)
            epsilon(comma.end, item.start)
        }
        let comma = literal(",")
        epsilon(item.end, comma.start)
        epsilon(comma.end, item.start)
        let close = literal("]")
        epsilon(item.end, close.start)
        if minItems == 0 { epsilon(start.end, close.start) }
        return .init(start: start.start, end: close.end)
    }

    private mutating func boundedRepetition(
        ranges: [ClosedRange<UInt8>],
        minimum: Int,
        maximum: Int
    ) -> Fragment {
        let start = node()
        let end = node()
        var current = start
        if minimum == 0 { epsilon(current, end) }
        guard maximum > 0 else { return .init(start: start, end: end) }
        for count in 1 ... maximum {
            let next = node()
            for range in ranges { edge(current, range, next) }
            current = next
            if count >= minimum { epsilon(current, end) }
        }
        return .init(start: start, end: end)
    }

    /// Repeating valid UTF-8 scalar bytes, excluding ASCII controls and `<`
    /// (reserved as the Gemma quote-marker opener); with `GemmaGrammarText`
    /// on, `wideUTF8StringContent`.
    private mutating func utf8StringContent() -> Fragment {
        if GemmaGrammarText.enabled, !narrowsText { return wideUTF8StringContent() }
        let start = node()
        let end = node()
        nodes[start].permissiveStringLoop = true
        epsilon(start, end)
        edge(start, 0x20 ... 0x3B, start)
        edge(start, 0x3D ... 0x7E, start)

        func path(
            _ builder: inout GemmaByteNFABuilder,
            _ ranges: [ClosedRange<UInt8>]
        ) {
            var current = start
            for (index, range) in ranges.enumerated() {
                let next = index == ranges.count - 1 ? start : builder.node()
                builder.edge(current, range, next)
                current = next
            }
        }
        path(&self, [0xC2 ... 0xDF, 0x80 ... 0xBF])
        path(&self, [0xE0 ... 0xE0, 0xA0 ... 0xBF, 0x80 ... 0xBF])
        path(&self, [0xE1 ... 0xEC, 0x80 ... 0xBF, 0x80 ... 0xBF])
        path(&self, [0xED ... 0xED, 0x80 ... 0x9F, 0x80 ... 0xBF])
        path(&self, [0xEE ... 0xEF, 0x80 ... 0xBF, 0x80 ... 0xBF])
        path(&self, [
            0xF0 ... 0xF0, 0x90 ... 0xBF, 0x80 ... 0xBF, 0x80 ... 0xBF,
        ])
        path(&self, [
            0xF1 ... 0xF3, 0x80 ... 0xBF, 0x80 ... 0xBF, 0x80 ... 0xBF,
        ])
        path(&self, [
            0xF4 ... 0xF4, 0x80 ... 0x8F, 0x80 ... 0xBF, 0x80 ... 0xBF,
        ])
        return .init(start: start, end: end)
    }

    /// `GemmaGrammarText`'s free string: valid UTF-8 scalar bytes, tab, line
    /// feed and carriage return, and `<` wherever it does not spell one of
    /// `GemmaGrammarText.refusedSpellings` (the structural markers and every
    /// Gemma 4 added token's spelling).
    ///
    /// Every marker starts with `<` and holds no other `<`, so the content is
    /// one loop state with no pending `<` (the only state flagged as a
    /// permissive string loop, whose string-safe tokens hold no `<`) and a
    /// trie of the markers' proper prefixes. A byte that would complete a
    /// marker has no edge; `<` restarts the trie; any other byte returns to
    /// the loop. Every trie state may end the string, and the closing quote
    /// marker that follows cannot overlap the text before it (no marker has
    /// `<` past its first byte), so the content's first full quote marker is
    /// the one that closes it. The UTF-8 continuation states are shared.
    private mutating func wideUTF8StringContent() -> Fragment {
        let loop = node()
        let end = node()
        nodes[loop].permissiveStringLoop = true
        epsilon(loop, end)

        // Shared continuation states: `one` expects one more continuation
        // byte, `two` two more; the rest guard the first continuation byte of
        // E0, ED, F0, F1-F3 and F4 sequences.
        let one = node(), two = node()
        let e0 = node(), ed = node(), f0 = node(), f1 = node(), f4 = node()
        edge(one, 0x80 ... 0xBF, loop)
        edge(two, 0x80 ... 0xBF, one)
        edge(e0, 0xA0 ... 0xBF, one)
        edge(ed, 0x80 ... 0x9F, one)
        edge(f0, 0x90 ... 0xBF, two)
        edge(f1, 0x80 ... 0xBF, two)
        edge(f4, 0x80 ... 0x8F, two)

        /// The edges from `state` for every byte that is not `<` and not in
        /// `except`, back to the loop (or into a UTF-8 sequence that ends there).
        func plain(_ builder: inout GemmaByteNFABuilder, from state: Int, except: Set<UInt8>) {
            let ranges: [(ClosedRange<UInt8>, Int)] = [
                (0x09 ... 0x0A, loop), (0x0D ... 0x0D, loop), (0x20 ... 0x3B, loop), (0x3D ... 0x7E, loop),
                (0xC2 ... 0xDF, one), (0xE0 ... 0xE0, e0), (0xE1 ... 0xEC, two), (0xED ... 0xED, ed),
                (0xEE ... 0xEF, two), (0xF0 ... 0xF0, f0), (0xF1 ... 0xF3, f1), (0xF4 ... 0xF4, f4),
            ]
            for (range, destination) in ranges {
                var low: Int?
                for value in Int(range.lowerBound) ... Int(range.upperBound) {
                    if except.contains(UInt8(value)) {
                        if let start = low { builder.edge(state, UInt8(start) ... UInt8(value - 1), destination) }
                        low = nil
                    } else if low == nil {
                        low = value
                    }
                }
                if let start = low { builder.edge(state, UInt8(start) ... range.upperBound, destination) }
            }
        }
        plain(&self, from: loop, except: [])

        let markers = GemmaGrammarText.refusedSpellings.map { Array($0.utf8) }
        let full = Set(markers)
        var prefixes: [[UInt8]: Int] = [:]
        for marker in markers {
            for length in 1 ..< marker.count where prefixes[Array(marker.prefix(length))] == nil {
                let state = node()
                epsilon(state, end)
                prefixes[Array(marker.prefix(length))] = state
            }
        }
        let opener = prefixes[[0x3C]]!
        edge(loop, 0x3C ... 0x3C, opener)
        for (prefix, state) in prefixes {
            var handled: Set<UInt8> = [0x3C]
            for marker in markers where marker.count > prefix.count && Array(marker.prefix(prefix.count)) == prefix {
                let byte = marker[prefix.count]
                handled.insert(byte)
                // The byte that completes a marker has no edge: the content
                // cannot spell it, even were that marker a prefix of another.
                if !full.contains(prefix + [byte]), let next = prefixes[prefix + [byte]] {
                    edge(state, byte ... byte, next)
                }
            }
            edge(state, 0x3C ... 0x3C, opener)
            plain(&self, from: state, except: handled)
        }
        return .init(start: loop, end: end)
    }

    private static func numberString(_ value: Double) -> String {
        if let integer = Int(exactly: value) {
            return String(integer)
        }
        return String(value)
    }

    mutating func build(
        tools: [CompiledToolSchema],
        allowsParallel: Bool
    ) throws -> GemmaByteNFA {
        let calls = try tools.map { tool -> Fragment in
            sequence([
                literal("<|tool_call>call:"),
                literal(tool.name),
                literal("{"),
                try topLevelArguments(tool.parameters),
                literal("}<tool_call|>"),
            ])
        }
        guard !calls.isEmpty else {
            throw ToolConstraintSchemaError.invalid(
                "tool grammar has no declared functions")
        }
        let call = alternate(calls)
        let start = node()
        let accept = node()
        epsilon(start, call.start)
        epsilon(call.end, accept)
        if allowsParallel {
            epsilon(accept, call.start)
        }
        return GemmaByteNFA(
            nodes: nodes,
            start: start,
            accepting: [accept],
            minBytesToAccept: Self.minimumByteDistances(nodes: nodes, accepting: [accept]))
    }

    /// `build` for a forced call, which cannot be served without its grammar.
    /// One within `maxStates` is exactly the one `build` returns. Past it, lists
    /// without `maxItems` repeat an item (`repeatsOpenLists`), and only if that
    /// is still too large is free text narrowed too (`narrowsText`):
    /// `ToolConstraintSchemaCompiler.grammarCost` charges a free string 24, near
    /// the narrow one's 32 states and far from the wide one's 182.
    static func forced(tools: [CompiledToolSchema], allowsParallel: Bool) throws -> GemmaByteNFA {
        for (repeatsOpenLists, narrowsText) in [(false, false), (true, false), (true, true)] {
            var builder = GemmaByteNFABuilder()
            builder.repeatsOpenLists = repeatsOpenLists
            builder.narrowsText = narrowsText
            do {
                let nfa = try builder.build(tools: tools, allowsParallel: allowsParallel)
                if nfa.nodes.count <= maxStates { return nfa }
            } catch let error as ToolConstraintSchemaError where error == stateLimitError {}
        }
        throw stateLimitError
    }

    private static func minimumByteDistances(
        nodes: [GemmaByteNFA.Node],
        accepting: Set<Int>
    ) -> [Int] {
        let infinity = Int.max / 4
        var distances = [Int](repeating: infinity, count: nodes.count)
        for state in accepting { distances[state] = 0 }
        var changed = true
        while changed {
            changed = false
            for state in nodes.indices.reversed() {
                var best = distances[state]
                for destination in nodes[state].epsilon {
                    best = min(best, distances[destination])
                }
                for edge in nodes[state].edges where distances[edge.destination] < infinity {
                    best = min(best, distances[edge.destination] + 1)
                }
                if best < distances[state] {
                    distances[state] = best
                    changed = true
                }
            }
        }
        return distances
    }
}
