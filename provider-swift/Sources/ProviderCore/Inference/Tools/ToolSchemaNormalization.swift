import Foundation

/// Defends Gemma-style chat templates that render `{{ value['type'] | upper }}`
/// over each tool parameter against schemas that omit an explicit `type` — a
/// legitimate OpenAI shape (e.g. an `enum`-only or `anyOf` property). Without a
/// `type`, the Jinja `| upper` filter operates on an undefined value and the
/// render throws, surfacing to the consumer as a 500 (DAR-130). We inject a
/// default `type` into every JSON-Schema node under each tool's
/// `function.parameters` before the request is decoded, so the template always
/// has a string to upper-case.
///
/// This is pure Foundation JSON surgery applied at the single inbound decode
/// boundary (`ProviderLoop.decodeOpenAIRequest`): the chat-template code in
/// mlx-swift-lm is left untouched, and non-tool requests pay zero cost (the work
/// is gated on the body actually carrying `tools`).
enum ToolSchemaNormalization {
    static let originalBooleanSchemaKey =
        "x-darkbloom-original-boolean-schema"
    static let metadataProtocolVersion = 1

    private static let originalBooleanSchemaKeyBytes = Data(originalBooleanSchemaKey.utf8)
    private static let toolsKeyBytes = Data("\"tools\"".utf8)
    /// Every character of `originalBooleanSchemaKey` and `"tools"` is ASCII
    /// (`U+002D..U+007A`), so any JSON `\uXXXX`-escaped spelling must contain
    /// the byte sequence `\u00`.
    private static let asciiUnicodeEscapePrefixBytes = Data("\\u00".utf8)

    static func containsReservedMetadata(in data: Data) -> Bool {
        // Cheap UTF-8 byte-substring prefilter so requests without the reserved
        // metadata key (and without ASCII `\u00` JSON escapes that could spell
        // it) never invoke `JSONSerialization.jsonObject`. Fall through on any
        // NUL byte or UTF-16/UTF-32 BOM so standalone callers passing non-UTF-8
        // JSON accepted by `JSONSerialization` can never bypass validation.
        let hasNonUTF8EncodingSignal = data.contains(0)
            || (data.count >= 2 && (
                (data[data.startIndex] == 0xFE && data[data.index(after: data.startIndex)] == 0xFF)
                || (data[data.startIndex] == 0xFF && data[data.index(after: data.startIndex)] == 0xFE)))
        let hasLiteralKeyAndTools =
            data.range(of: originalBooleanSchemaKeyBytes) != nil
            && data.range(of: toolsKeyBytes) != nil
        guard hasNonUTF8EncodingSignal
            || hasLiteralKeyAndTools
            || data.range(of: asciiUnicodeEscapePrefixBytes) != nil
        else {
            return false
        }
        return containsReservedMetadataStructurally(in: data)
    }

    static func containsReservedMetadataStructurally(in data: Data) -> Bool {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let tools = root["tools"] as? [Any]
        else {
            return false
        }
        return tools.contains { tool in
            guard let tool = tool as? [String: Any],
                let function = tool["function"] as? [String: Any],
                let parameters = function["parameters"]
            else {
                return false
            }
            return schemaContainsReservedMetadata(parameters)
        }
    }

    /// Upper bound on the body we'll JSON round-trip for tool-schema normalization.
    /// Tool definitions are tiny (KB), so a multi-MB body — e.g. a long prompt that
    /// merely contains the word "tools" — should not trigger a full parse + recursive
    /// traversal. Above this we skip normalization, bounding the cost on the
    /// (already size-capped) inference path.
    static let maxNormalizationBytes = 4 * 1024 * 1024
    /// Upper bound on schema nodes one normalization call visits per request.
    /// Each positional `{}` or boolean becomes a two-key map, so a few MiB of
    /// them rewrite to tens of MiB and hundreds of MiB of objects; past this
    /// many nodes the body is left unchanged, as an oversized one is. Real
    /// tool sets are a small fraction of it.
    static let maxNormalizedNodes = 100_000
    /// Deepest schema level a pass walks, the root at 0. Ingress refuses a
    /// body nested past ``JSONNestingLimit/maximumDepth`` JSON levels, and
    /// each schema level is at least one of them, so no admitted request
    /// reaches it; a caller that skipped ingress is refused here instead.
    static let maxSchemaDepth = JSONNestingLimit.maximumDepth
    /// Longest local `$ref` the schema walks follow. Following one costs its
    /// length, and one `$defs` entry can be reached from every property, so
    /// a longer pointer is left unresolved; real ones are a few dozen bytes.
    static let maxReferenceBytes = 1_024

    /// `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH`: on by default. A body whose tool
    /// schemas the repair leaves unchanged and whose numbers are safe to
    /// decode directly is returned as the caller's own bytes, so the
    /// decode that follows reads the same JSON on the single-parse
    /// `InboundChatRequest` fast path without a second serialization of the
    /// whole body. A body the repair changes is re-encoded as before.
    /// Set to `0`, `false`, `no`, or `off` to disable. Read once per process.
    static let passthroughEnvironmentKey = "DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH"
    static let passthroughDefault = true
    static let passthroughEnabled = isPassthroughEnabled(
        ProcessInfo.processInfo.environment[passthroughEnvironmentKey])

    /// One task's passthrough setting in tests; nil reads `passthroughEnabled`.
    @TaskLocal static var passthroughOverride: Bool?

    static func isPassthroughEnabled(_ value: String?) -> Bool {
        guard let value else { return passthroughDefault }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(normalized)
    }

    struct NodeBudgetExceeded: Error {}

    /// The work one normalization call may do over a request's tool schemas:
    /// ``maxNormalizedNodes`` in all, shared by every tool and every pass of
    /// the call, so neither the number of tools nor the number of passes
    /// multiplies it. Every node a pass visits and every member of a `type`
    /// list is charged. A walk deeper than ``maxSchemaDepth`` is refused
    /// before it goes further.
    struct NodeBudget {
        private(set) var remaining: Int

        init(nodes: Int = ToolSchemaNormalization.maxNormalizedNodes) {
            remaining = nodes
        }

        var isSpent: Bool { remaining < 0 }

        mutating func charge(_ count: Int = 1) throws {
            remaining -= count
            guard remaining >= 0 else { throw NodeBudgetExceeded() }
        }

        /// Charges one node at `depth` schema levels below the root.
        mutating func visit(depth: Int) throws {
            if remaining & 255 == 0 { try Task.checkCancellation() }
            guard depth <= ToolSchemaNormalization.maxSchemaDepth else { throw NodeBudgetExceeded() }
            try charge()
        }
    }

    /// Return `data` with default `type`s injected into tool parameter schemas.
    /// Fast-paths out (returns the input unchanged) when the body carries no
    /// `tools`, when it isn't a JSON object we can repair, or when it is past
    /// ``maxNormalizationBytes`` or its schemas past ``maxNormalizedNodes``.
    /// With ``passthroughEnabled`` (or a task's ``passthroughOverride``), a body
    /// whose tools the repair leaves the same JSON (``sameJSON(_:_:)``) can
    /// skip serialization if the original number literals are also safe.
    static func ensureParameterTypes(in data: Data) -> Data {
        ensureParameterTypes(in: data, intrinsicTracking: intrinsicTracking)
    }

    // Only an explicit `1` substitutes rewrite tracking for structural comparison.
    private static let intrinsicTracking = ProcessInfo.processInfo.environment[passthroughEnvironmentKey] == "1"

    static func ensureParameterTypes(in data: Data, intrinsicTracking: Bool) -> Data {
        // Bound the work: skip the round-trip for oversized bodies (see the constant).
        guard data.count <= maxNormalizationBytes else { return data }
        // Cheap gate: only pay the JSON round-trip for requests that carry tools.
        guard data.range(of: toolsKeyBytes) != nil else { return data }
        guard var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tools = root["tools"] as? [Any]
        else {
            return data
        }
        var budget = NodeBudget()
        var rewritten = false
        let normalizedTools: [Any]
        do {
            normalizedTools = try tools.map { tool in
                guard var toolDict = tool as? [String: Any],
                      var function = toolDict["function"] as? [String: Any],
                      let parameters = function["parameters"]
                else { return tool }
                function["parameters"] = try injectTypes(
                    parameters, positional: false, writesRenderTypes: true, depth: 0, budget: &budget, changed: &rewritten)
                toolDict["function"] = function
                return toolDict
            }
        } catch {
            return data
        }
        if passthroughOverride ?? passthroughEnabled,
            intrinsicTracking ? !rewritten : sameJSON(tools, normalizedTools),
            hasSafeNumberLiterals(data) {
            return data
        }
        root["tools"] = normalizedTools
        guard let out = try? JSONSerialization.data(withJSONObject: root) else { return data }
        return out
    }

    /// JSONSerialization may already have rounded a literal that JSONDecoder
    /// reads as an exact Int (e.g. 9007199254740993.0). Check the original
    /// bytes, not NSNumber, across the whole body the old path re-encodes.
    /// JSONSerialization has validated the syntax. Admit only safe integers
    /// (including zero-only fractional suffixes); leave exponents, fractions
    /// and signed zero to the legacy path rather than predict its rounding.
    private static func hasSafeNumberLiterals(_ data: Data) -> Bool {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var i = 0
            while i < bytes.count {
                switch bytes[i] {
                case 0: return false // Non-UTF-8 input.
                case 0x22: // Skip strings, including escaped quotes.
                    i += 1
                    while i < bytes.count, bytes[i] != 0x22 {
                        i += bytes[i] == 0x5c ? 2 : 1
                    }
                    i += 1
                case 0x2d, 0x30...0x39:
                    let negative = bytes[i] == 0x2d
                    if negative { i += 1 }
                    var magnitude: UInt64 = 0
                    while i < bytes.count, (0x30...0x39).contains(bytes[i]) {
                        magnitude = magnitude * 10 + UInt64(bytes[i] - 0x30)
                        guard magnitude < 1 << 53 else { return false }
                        i += 1
                    }
                    if negative && magnitude == 0 { return false }
                    if i < bytes.count, bytes[i] == 0x2e {
                        i += 1
                        while i < bytes.count, bytes[i] == 0x30 { i += 1 }
                    }
                    if i < bytes.count, ![0x20, 0x09, 0x0a, 0x0d, 0x2c, 0x5d, 0x7d].contains(bytes[i]) {
                        return false
                    }
                default: i += 1
                }
            }
            return true
        }
    }

    /// Whether two JSONSerialization trees are the same JSON: objects with the
    /// same keys and the same values, arrays the same in order, equal strings,
    /// null, and booleans equal only to booleans and numbers only to numbers
    /// (`NSNumber.isEqual` alone would take `1` for `true`).
    static func sameJSON(_ lhs: Any, _ rhs: Any) -> Bool {
        if let left = lhs as? [String: Any] {
            guard let right = rhs as? [String: Any], left.count == right.count else { return false }
            return left.allSatisfy { key, value in right[key].map { sameJSON(value, $0) } ?? false }
        }
        if let left = lhs as? [Any] {
            guard let right = rhs as? [Any], left.count == right.count else { return false }
            return zip(left, right).allSatisfy { sameJSON($0, $1) }
        }
        let leftBoolean = isJSONBoolean(lhs), rightBoolean = isJSONBoolean(rhs)
        if leftBoolean || rightBoolean {
            guard leftBoolean, rightBoolean, let left = lhs as? Bool, let right = rhs as? Bool else { return false }
            return left == right
        }
        if let left = lhs as? String {
            guard let right = rhs as? String else { return false }
            return left == right
        }
        if lhs is NSNull { return rhs is NSNull }
        guard let left = lhs as? NSNumber, let right = rhs as? NSNumber else { return false }
        return left == right
    }

    /// Recursively default-fill `type` on JSON-Schema nodes, starting from a
    /// tool's schema home (a NON-positional root: a bare `{}` parameters object
    /// stays `{}`, and a type is only invented when the map carries a schema
    /// marker key). The inferred default favours structure: object when it has
    /// properties, array when it has items, otherwise string.
    ///
    /// Semantically mirrors the coordinator's Go `injectDefaultTypes`
    /// (`coordinator/api/toolschema.go`) including its POSITIONAL rule: any
    /// value in a schema-positional slot — under `properties` /
    /// `patternProperties`, `items` (including tuple-form members),
    /// `prefixItems`, a map-valued `additionalProperties`, or a member of
    /// `anyOf`/`oneOf`/`allOf` — IS a schema by definition, so it needs no
    /// marker-key evidence: booleans (the valid allow/deny-all shorthand)
    /// become render-safe string schemas carrying their original semantic
    /// value, and maps are guaranteed a string `type`.
    ///
    /// `budget` is shared by every schema and pass of the caller's call
    /// (``NodeBudget``); the walk throws ``NodeBudgetExceeded`` once it is
    /// spent or a schema nests past ``maxSchemaDepth``, and the caller then
    /// leaves that schema, and every one the budget no longer covers, as it
    /// was given.
    ///
    /// With `writesRenderTypes` false the walk writes a type only where the
    /// node declares exactly one (`singleTypeOfList`, `singleInferredType`):
    /// a `type` list of two or more types stays a list, a union of several
    /// types, a `{}`, a `$ref` or an annotation-only node stays typeless, and
    /// a positional boolean becomes `{}`. Every other step is the repair's.
    /// On a schema the repair already typed those steps have nothing to do,
    /// so both settings give the same tree.
    static func injectDefaultTypes(
        _ node: Any, writesRenderTypes: Bool = true, budget: inout NodeBudget
    ) throws -> Any {
        var changed = false
        return try injectTypes(node, positional: false, writesRenderTypes: writesRenderTypes, depth: 0, budget: &budget, changed: &changed)
    }

    /// Traversal core behind ``injectDefaultTypes(_:writesRenderTypes:budget:)``;
    /// `positional` reports whether `node` sits in a schema-positional slot
    /// (see the mirror note above). Arrays keep positionality for their
    /// members (tuple-form `items`, `prefixItems`, union member lists).
    private static func injectTypes(
        _ node: Any, positional: Bool, writesRenderTypes: Bool, depth: Int, budget: inout NodeBudget, changed: inout Bool
    ) throws -> Any {
        try budget.visit(depth: depth)
        func child(_ value: Any, positional: Bool = true) throws -> Any {
            try injectTypes(
                value, positional: positional, writesRenderTypes: writesRenderTypes, depth: depth + 1,
                budget: &budget, changed: &changed)
        }
        if positional, isJSONBoolean(node) {
            changed = true
            guard writesRenderTypes else { return [String: Any]() }
            return [
                "type": "string",
                originalBooleanSchemaKey: node,
            ] as [String: Any]
        }
        if let arr = node as? [Any] {
            return try arr.map { try child($0, positional: positional) }
        }
        guard var dict = node as? [String: Any] else { return node }
        // An EMPTY positional map is the `{}` "anything" schema — semantically
        // identical to the boolean `true` schema, so it gets the same
        // render-safe rewrite: a string type for the template plus the marker
        // so auto validation restores allow-all semantics instead of
        // enforcing the synthetic string type.
        if positional, dict.isEmpty, writesRenderTypes {
            changed = true
            return [
                "type": "string",
                originalBooleanSchemaKey: true,
            ] as [String: Any]
        }

        for key in ["properties", "patternProperties"] {
            if let props = dict[key] as? [String: Any] {
                dict[key] = try props.mapValues { try child($0) }
            }
        }
        if let items = dict["items"] {
            dict["items"] = try child(items)
        }
        if let prefix = dict["prefixItems"] as? [Any] {
            dict["prefixItems"] = try prefix.map { try child($0) }
        }
        // additionalProperties may itself be a schema (map-shaped params, e.g.
        // {"additionalProperties":{"type":"string"}}) — recurse so its inner schema
        // gets a default type too. A bare `true`/`false` is left untouched (the
        // standard allow/deny-all switch; templates never subscript it) — only
        // the MAP-valued form is schema-positional.
        if let addl = dict["additionalProperties"], addl is [String: Any] {
            dict["additionalProperties"] = try child(addl)
        }
        for key in ["anyOf", "oneOf", "allOf"] {
            if let variants = dict[key] as? [Any] {
                dict[key] = try variants.map { try child($0) }
            }
        }
        if positional, writesRenderTypes,
            let constant = constantMarkedCombinator(dict)
        {
            changed = true
            var replacement = constant.annotations
            replacement["type"] = "string"
            replacement[originalBooleanSchemaKey] = constant.accepts
            return replacement
        }
        if dict["type"] == nil,
            nullableCombinatorUnion(dict),
            dict["nullable"] as? Bool != true
        {
            dict["nullable"] = true
            changed = true
        }
        // A typeless node whose const/enum admits null beside a concrete
        // value keeps null validity through the standard `nullable` key,
        // exactly like the array-form type collapse below.
        if dict["type"] == nil,
            let finite = finiteValueTypes(for: dict),
            finite.sawNull, !finite.concrete.isEmpty,
            dict["nullable"] as? Bool != true
        {
            dict["nullable"] = true
            changed = true
        }

        // A type that is PRESENT but not a string crashes `| upper` just like a
        // missing one. The common real-world shape is the JSON-Schema array form
        // for nullable fields — `"type": ["string","null"]` — which Pydantic
        // emits for every Optional[...] tool parameter. Collapse it to a single
        // representative string (never delete the key: a node whose only content
        // is its type would not be refilled below and would crash anyway). A
        // scalar non-string `type` (e.g. `"type": 123`) collapses the same way,
        // to the structural inference. Nullability is preserved losslessly: the
        // gemma template natively renders the standard `nullable` key, so
        // collapsing away a "null" member sets it to true. An explicit false
        // cannot override the union's null member without changing semantics.
        //
        // Each member of a `type` list is read here and may become a union
        // branch below, so the list is charged one node per member before
        // it is read.
        if let list = dict["type"] as? [Any] {
            try budget.charge(list.count)
        }
        if let t = dict["type"], !(t is String),
            writesRenderTypes || singleTypeOfList(t) != nil
        {
            changed = true
            let members =
                (t as? [Any])?.compactMap { ($0 as? String)?.lowercased() } ?? []
            if members.contains("null"), members.contains(where: { $0 != "null" }),
                dict["nullable"] as? Bool != true {
                dict["nullable"] = true
            }
            // A multi-concrete array (`["string","integer"]`) declares a real
            // union the single render type cannot carry: the render pipeline
            // needs one `value['type'] | upper` string, but the
            // post-generation validator enforces what is on the wire, so
            // keeping only the first member would reject schema-valid
            // emissions of every other branch. JSON Schema defines the array
            // form as exactly an anyOf of its single types, so the surviving
            // concrete members are mirrored into `anyOf` — that survives the
            // wire, and the validator prefers union branches over the sibling
            // render type. A node that already carries a combinator keeps the
            // conjunctive semantics its author wrote (layering a second union
            // would change them); that pathological shape stays knowingly
            // narrowed to the first member. Mirrors: null member → `nullable`
            // (above), concrete members → `anyOf` (here).
            var seen = Set<String>()
            let concrete = members.filter { $0 != "null" && seen.insert($0).inserted }
            if concrete.count >= 2,
                dict["anyOf"] == nil, dict["oneOf"] == nil, dict["allOf"] == nil
            {
                dict["anyOf"] = concrete.map { ["type": $0] as [String: Any] }
            }
            dict["type"] = collapsedType(members: members, in: dict)
        }

        // A positional node IS a schema by definition, so a missing type is
        // always filled; a non-positional map (a tool schema root) still needs
        // marker-key evidence before we invent one.
        if dict["type"] == nil, positional || looksLikeSchemaNode(dict) {
            let injected = writesRenderTypes ? inferredType(for: dict) : singleInferredType(for: dict)
            if let injected {
                dict["type"] = injected
                changed = true
            }
        }

        // An OBJECT-typed schema node must carry a mapping `properties` —
        // otherwise the served Gemma template's OBJECT branch falls back to
        // iterating the node's OWN keys (`filter_keys=true`) as property
        // schemas; containers like `patternProperties` carry no `type`, so
        // `value['type'] | upper` throws. Mirrors coordinator toolschema.go
        // and gemma4 enforcement invariant 4; runs AFTER type resolution so
        // inferred-object nodes are covered, and is render-neutral elsewhere
        // (an empty dict is falsy in Jinja truthiness guards).
        if let t = dict["type"] as? String, t.uppercased() == "OBJECT",
            !(dict["properties"] is [String: Any]) {
            dict["properties"] = [String: Any]()
            changed = true
        }
        return dict
    }

    private static let schemaAnnotationKeys: Set<String> = [
        "$anchor", "$comment", "$id", "$schema", "default", "deprecated",
        "description", "examples", "readOnly", "title", "writeOnly",
    ]

    private static func renderMarkerBoolean(_ dict: [String: Any]) -> Bool? {
        guard dict["type"] as? String == "string",
            let rawMarker = dict[originalBooleanSchemaKey],
            isJSONBoolean(rawMarker),
            let marker = rawMarker as? Bool
        else {
            return nil
        }
        guard dict.keys.allSatisfy({
            $0 == "type" || $0 == originalBooleanSchemaKey
                || schemaAnnotationKeys.contains($0)
        }) else {
            return nil
        }
        return marker
    }

    private static func constantMarkedCombinator(
        _ dict: [String: Any]
    ) -> (accepts: Bool, annotations: [String: Any])? {
        let combinators = ["anyOf", "oneOf", "allOf"].filter { dict[$0] != nil }
        guard combinators.count == 1, let combinator = combinators.first,
            dict.keys.allSatisfy({
                $0 == combinator || schemaAnnotationKeys.contains($0)
            }),
            let variants = dict[combinator] as? [Any], !variants.isEmpty
        else {
            return nil
        }
        let known = variants.compactMap { variant -> Bool? in
            guard let object = variant as? [String: Any] else { return nil }
            return renderMarkerBoolean(object)
        }
        let trueCount = known.count(where: { $0 })
        let accepts: Bool
        switch combinator {
        case "allOf" where known.contains(false):
            accepts = false
        case "allOf" where known.count == variants.count:
            accepts = true
        case "anyOf" where trueCount > 0:
            accepts = true
        case "anyOf" where known.count == variants.count:
            accepts = false
        case "oneOf" where known.count == variants.count:
            accepts = trueCount == 1
        default:
            return nil
        }
        return (
            accepts,
            dict.filter { schemaAnnotationKeys.contains($0.key) }
        )
    }

    private static func schemaContainsReservedMetadata(_ node: Any) -> Bool {
        if let array = node as? [Any] {
            return array.contains(where: schemaContainsReservedMetadata)
        }
        guard let object = node as? [String: Any] else { return false }
        if object[originalBooleanSchemaKey] != nil { return true }
        for key in [
            "additionalProperties", "additionalItems", "contains", "contentSchema",
            "if", "then", "else", "not", "propertyNames",
            "unevaluatedItems", "unevaluatedProperties", "items",
        ] {
            if let child = object[key], schemaContainsReservedMetadata(child) {
                return true
            }
        }
        for key in ["allOf", "anyOf", "oneOf", "prefixItems"] {
            if let children = object[key] as? [Any],
                children.contains(where: schemaContainsReservedMetadata)
            {
                return true
            }
        }
        for key in [
            "properties", "patternProperties", "dependentSchemas",
            "dependencies", "definitions", "$defs",
        ] {
            if let children = object[key] as? [String: Any],
                children.values.contains(where: schemaContainsReservedMetadata)
            {
                return true
            }
        }
        return false
    }

    /// Marker-key evidence gate for NON-positional nodes (the tool schema
    /// roots): only maps carrying a JSON-Schema marker key receive a defaulted
    /// `type` there.
    private static func looksLikeSchemaNode(_ dict: [String: Any]) -> Bool {
        for key in [
            "properties", "patternProperties", "items", "prefixItems",
            "additionalProperties", "enum", "description", "anyOf", "oneOf", "allOf",
        ] where dict[key] != nil {
            return true
        }
        return false
    }

    /// True only for a REAL boolean. JSONSerialization delivers JSON booleans
    /// as `NSNumber` (CFBoolean), and `as? Bool` alone would also match numeric
    /// 0/1 NSNumbers — a schema value of `0`/`1` must NOT be mistaken for a
    /// boolean schema, so the underlying CF type is checked.
    private static func isJSONBoolean(_ node: Any) -> Bool {
        if type(of: node) == Bool.self { return true }
        guard let number = node as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func nullableCombinatorUnion(
        _ dict: [String: Any]
    ) -> Bool {
        for key in ["anyOf", "oneOf"] {
            guard let variants = dict[key] as? [[String: Any]] else { continue }
            var hasNull = false
            var hasConcrete = false
            for variant in variants {
                hasNull = hasNull || variant["nullable"] as? Bool == true
                let members: [String]
                if let type = variant["type"] as? String {
                    members = [type.lowercased()]
                } else {
                    members =
                        (variant["type"] as? [Any])?
                        .compactMap { ($0 as? String)?.lowercased() } ?? []
                }
                hasNull = hasNull || members.contains("null")
                hasConcrete = hasConcrete || members.contains(where: { $0 != "null" })
            }
            if hasNull && hasConcrete { return true }
        }
        return false
    }

    /// Collapse a non-string `type` value (pre-extracted string members of the
    /// array form) to one renderable string: the first concrete (non-"null")
    /// member, the lone "null" when that is all the array declares, else fall
    /// back to structural inference.
    private static func collapsedType(members: [String], in dict: [String: Any]) -> String {
        if let concrete = members.first(where: { $0 != "null" }) {
            return concrete
        }
        if let nullOnly = members.first {
            return nullOnly
        }
        return inferredType(for: dict)
    }

    /// The one type a `type` value other than a string declares: its single
    /// concrete member (`["string","null"]`), or `null` when that is all it
    /// lists. Nil for two or more concrete members or no type name at all.
    private static func singleTypeOfList(_ type: Any) -> String? {
        let members = (type as? [Any])?.compactMap { ($0 as? String)?.lowercased() } ?? []
        let concrete = Set(members.filter { $0 != "null" })
        if concrete.count == 1 { return concrete.first }
        return concrete.isEmpty ? members.first : nil
    }

    /// `inferredType` where the node declares its type: its structure, a
    /// union whose typed members share one non-null type, its finite values
    /// (`const` / `enum`), or assertions of one type family. Nil where
    /// `inferredType` would pick a union's first member among several or fall
    /// back to `string`: the node then stays without a type.
    private static func singleInferredType(for dict: [String: Any]) -> String? {
        if dict["properties"] != nil || dict["patternProperties"] != nil
            || dict["additionalProperties"] != nil {
            return "object"
        }
        if dict["items"] != nil || dict["prefixItems"] != nil {
            return "array"
        }
        var unionTypes = Set<String>()
        for key in ["anyOf", "oneOf", "allOf"] {
            for variant in dict[key] as? [Any] ?? [] {
                if let v = variant as? [String: Any], renderMarkerBoolean(v) == nil,
                    let t = v["type"] as? String, t != "null" {
                    unionTypes.insert(t)
                }
            }
        }
        if !unionTypes.isEmpty {
            return unionTypes.count == 1 ? unionTypes.first : nil
        }
        // Finite values keep the repair's type, which shows them (`"a" | "b"`).
        if finiteValueTypes(for: dict) != nil {
            return inferredType(for: dict)
        }
        let families = assertionFamilyTypes(for: dict)
        return families.count == 1 ? families.first : nil
    }

    /// Structural default for a schema node's `type`: object when it has
    /// properties / patternProperties / additionalProperties, array when it has
    /// items / prefixItems, a union member's type when it is an
    /// anyOf/oneOf/allOf (skipping "null" — mislabelling a union as a string
    /// would be wrong), the single concrete type of its const/enum values when
    /// the node declares finite values (a typeless `{"const":1}` accepts 1, so
    /// the injected render type must be "number", not "string" — the string
    /// default would make every schema-valid emission fail post-generation
    /// validation), otherwise string.
    private static func inferredType(for dict: [String: Any]) -> String {
        if dict["properties"] != nil || dict["patternProperties"] != nil
            || dict["additionalProperties"] != nil {
            return "object"
        }
        if dict["items"] != nil || dict["prefixItems"] != nil {
            return "array"
        }
        if let unionType = unionMemberType(dict) {
            return unionType
        }
        if let finite = finiteValueTypes(for: dict) {
            if finite.concrete.count == 1, let single = finite.concrete.first {
                return single
            }
            if finite.concrete.isEmpty, finite.sawNull {
                return "null"
            }
        }
        // Likewise a typeless `{"minimum":5}` accepts 6: infer the type its
        // assertion keywords constrain instead of the string default.
        let families = assertionFamilyTypes(for: dict)
        if families.count == 1, let family = families.first {
            return family
        }
        return "string"
    }

    /// Type-scoped assertion keyword -> the instance type it constrains.
    static let assertionFamilyByKeyword: [String: String] = [
        "minimum": "number",
        "maximum": "number",
        "exclusiveMinimum": "number",
        "exclusiveMaximum": "number",
        "multipleOf": "number",
        "minLength": "string",
        "maxLength": "string",
        "pattern": "string",
        "minItems": "array",
        "maxItems": "array",
        "uniqueItems": "array",
        "contains": "array",
        "minContains": "array",
        "maxContains": "array",
        "minProperties": "object",
        "maxProperties": "object",
        "required": "object",
    ]

    private static func assertionFamilyTypes(
        for dict: [String: Any]
    ) -> Set<String> {
        var families = Set<String>()
        for (keyword, family) in assertionFamilyByKeyword
        where dict[keyword] != nil {
            families.insert(family)
        }
        return families
    }

    /// JSON type names of a node's const/enum values: the set of concrete
    /// (non-null) member types plus whether null appears. nil when the node
    /// carries no const and no non-empty enum array.
    private static func finiteValueTypes(
        for dict: [String: Any]
    ) -> (concrete: Set<String>, sawNull: Bool)? {
        let values: [Any]
        if let constant = dict["const"] {
            values = [constant]
        } else if let members = dict["enum"] as? [Any], !members.isEmpty {
            values = members
        } else {
            return nil
        }
        var concrete = Set<String>()
        var sawNull = false
        for value in values {
            let name = jsonValueTypeName(value)
            if name == "null" {
                sawNull = true
            } else {
                concrete.insert(name)
            }
        }
        return (concrete, sawNull)
    }

    /// JSON-Schema type name for a JSONSerialization value. Integral and
    /// fractional numbers both report "number" — "number" admits integers
    /// under raw validation, so the coarser name is always safe. The boolean
    /// check precedes NSNumber (CFBoolean is an NSNumber; see isJSONBoolean).
    private static func jsonValueTypeName(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if isJSONBoolean(value) { return "boolean" }
        if value is NSNumber { return "number" }
        if value is String { return "string" }
        if value is [Any] { return "array" }
        if value is [String: Any] { return "object" }
        return "string"
    }

    /// Derive a representative `type` for a union node from the first member that
    /// declares a concrete, non-"null" type. Returns nil when none is found.
    private static func unionMemberType(_ dict: [String: Any]) -> String? {
        for key in ["anyOf", "oneOf", "allOf"] {
            guard let variants = dict[key] as? [Any] else { continue }
            for variant in variants {
                if let v = variant as? [String: Any],
                    renderMarkerBoolean(v) == nil,
                    let t = v["type"] as? String, t != "null" {
                    return t
                }
            }
        }
        return nil
    }
}
