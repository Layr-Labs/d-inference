// Copyright © 2026 Eigen Labs.

import Foundation
import Jinja
import MLXLMServer
import ProviderCoreFoundation

/// Tool declarations and earlier tool calls as the request wrote them, for a
/// request that asks for Transformers' rendering (`HFTemplateFilters`).
///
/// Transformers renders the client's own JSON: object members in the order
/// they were sent, `null` members and array items kept, and a number written
/// `1.0` printed as `1.0`. The prompt path decodes tools and arguments into
/// Swift dictionaries, which have no order, and `Jinja.Value(any:)` sorts
/// every object it bridges. Here the normalized values, which stay the
/// authority on content (schema repairs, family normalization), are rebuilt
/// as ordered `Jinja.Value`s against the request's own JSON:
/// - an object's members follow the request's order, then members the
///   provider added, sorted;
/// - a member or array item the request sent as `null`, which the generic
///   sanitizer drops, is restored;
/// - a number or Boolean equal to the request's keeps the request's type.
/// Tools come from the body's `tools` member (`Evidence`); arguments from
/// each call's own `function.arguments` string.
///
/// A request asks with `"_darkbloom_template_json": "transformers"`; on the
/// local API `DARKBLOOM_TEMPLATE_JSON=transformers` asks for every request.
/// A coordinator request asks only when the coordinator did not plan it for
/// its prompt cache (`ChatTemplateControls.servingCoordinatorRequest`). It
/// renders this way only on a path that read its body (`Evidence.capturing`);
/// any other request renders as before.
///
/// A family in `callerArgumentModelTypes` was trained on Transformers'
/// rendering of the caller's JSON, so every one of its requests, asked or
/// not, planned by the coordinator or not, text or media, renders:
/// - earlier calls' arguments from each call's own `function.arguments`
///   string: members in the order sent, `null` members and items kept;
/// - tool declarations as the body sent them (`Evidence.declarations`):
///   `null` members kept, numbers as written, no member the provider's
///   repairs add (an inferred `type`), matched by name to the declarations
///   the request offers after the provider's preparation.
/// Both are functions of the request's own JSON, so the same client JSON
/// always gives the same prompt (and prefix-cache key).
///
/// No object ever renders in a Swift dictionary's order, which differs from
/// one dictionary instance to another (each storage seeds its own hashing)
/// and from one process to the next. Members the request's JSON does not
/// order render sorted by key (`overlay`, `Qwen4NativeChatEncoding.json`,
/// `Jinja.Value(any:)`). A `callerArgumentModelTypes` request that declares
/// tools whose declarations as sent were not read (`declaredTools` nil) or
/// whose name the body does not hold exactly once therefore renders those
/// declarations sorted, and logs it (`logSortedDeclarations`): deterministic,
/// though not the order the model's reference renders.
enum TemplateJSONOrder {
    static let environmentKey = "DARKBLOOM_TEMPLATE_JSON"
    static let transformers = "transformers"

    /// Whether the request asked, whether its body was read, and its `tools`
    /// member in its own order.
    struct Evidence: Sendable, Equatable {
        var requested = false
        /// The body was read (`capturing`). A request whose path does not
        /// read it (the local batch route, `/v1/responses`), or whose `tools`
        /// do not parse within `NemotronSuperOrderedJSON`'s bounds, renders
        /// as before.
        var captured = false
        /// The body's `tools`; nil when it has none.
        var tools: [Value]?
        /// The body's `tools` as sent, read from every body whose decoded
        /// request declares tools, asked or not, for a
        /// `callerArgumentModelTypes` family; kept for a request the
        /// coordinator planned, whose plan renders them the same way. Nil
        /// when the path did not read the body or the parser refused it.
        var declarations: [Value]?
        /// The body lists every member of its top level and of `tools` in key
        /// order, as the coordinator's re-encoding does
        /// (`ToolOrderRestore.isKeySorted`). Read with `declarations`.
        var declarationsKeySorted = false
        /// Qwen4 renders `declarations` in their restored order
        /// (`ToolOrderRestore`): a key-sorted coordinator request the
        /// coordinator did not plan (`ChatTemplateControls.servingCoordinatorRequest`).
        var restoresDeclarationOrder = false

        /// On the local API the process environment can ask for every request.
        func askingLocally(environment: [String: String] = ProcessInfo.processInfo.environment) -> Evidence {
            guard !requested,
                environment[TemplateJSONOrder.environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() == TemplateJSONOrder.transformers
            else { return self }
            var copy = self
            copy.requested = true
            return copy
        }

        /// `declaresTools`: the decoded request declares tools, so their
        /// declarations are read as sent whether or not the request asked.
        func capturing(
            body: Data, declaresTools: Bool = false,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> Evidence {
            let asking = requested && !HFTemplateFilters.legacyRequested(environment: environment)
            guard asking || declaresTools else { return self }
            let member: Value?
            do { member = try NemotronSuperOrderedJSON.member("tools", of: body) } catch { return self }
            var copy = self
            if declaresTools, case .array(let tools)? = member {
                copy.declarations = tools
                copy.declarationsKeySorted = ToolOrderRestore.isKeySorted(tools: tools, body: body)
            }
            guard asking else { return copy }
            switch member {
            case .some(.array(let tools)):
                copy.captured = true
                copy.tools = tools
            case .none, .some(.null):
                copy.captured = true
                copy.tools = nil
            default: break
            }
            return copy
        }
    }

    static func asks(
        _ evidence: Evidence, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        evidence.requested && evidence.captured && !HFTemplateFilters.legacyRequested(environment: environment)
    }

    /// Families whose every request renders earlier calls' arguments
    /// (`orderingToolCalls`) and tool declarations (`declaredTools`) as the
    /// caller sent them. Inkling 2's template prints both with Transformers'
    /// `tojson`, which keeps the caller's member order and `null`s; its
    /// reference renders exactly that. Other families keep the provider's
    /// normalization unless the request asks.
    static let callerArgumentModelTypes: Set<String> = [
        Inkling2ModelIdentity.modelType, "qwen4_moe", "qwen4_moe_text",
    ]

    static func rendersCallerArguments(modelType: String?) -> Bool {
        modelType.map(callerArgumentModelTypes.contains) ?? false
    }

    /// The template input with Transformers' filters, ordered tools (passed
    /// as the `tools` context variable, since the tokenizer's `tools`
    /// parameter takes dictionaries it would sort) and ordered tool-call
    /// arguments. Unchanged unless the request asks and its family is listed
    /// in `HFTemplateFilters`, or is Nemotron-H, whose own filters already
    /// match Transformers' and which takes only the order. A media request is
    /// prepared outside this path and renders as before, so its recounts do too
    /// (a `callerArgumentModelTypes` family orders its media request's calls
    /// in `MediaIngest.buildUserInput`). A `callerArgumentModelTypes` family
    /// that did not ask still takes its calls' arguments as sent.
    static func apply(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?, request: OpenAIChatCompletionRequest,
        evidence: Evidence, modelType: String?,
        dropToolNulls: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
          additionalContext: [String: any Sendable]?) {
        guard !MediaIngest.hasMedia(request) else { return (messages, tools, additionalContext) }
        if rendersCallerArguments(modelType: modelType) {
            let messages = orderingToolCalls(in: messages, request: request)
            guard let tools else { return (messages, tools, additionalContext) }
            guard let declared = declaredTools(tools, evidence: ToolOrderRestore.restoring(evidence, modelType: modelType))
            else {
                // The body's declarations were not read: the tokenizer renders
                // these dictionaries sorted by key.
                logSortedDeclarations(tools.count, of: tools.count)
                return (messages, tools, additionalContext)
            }
            var context = additionalContext ?? [:]
            context["tools"] = Value.array(declared)
            return (messages, nil, context)
        }
        let transformersFilters = HFTemplateFilters.applies(modelType: modelType, environment: environment)
        guard asks(evidence, environment: environment),
            transformersFilters || NemotronTemplateFilters.applies(modelType: modelType)
        else { return (messages, tools, additionalContext) }
        var context = additionalContext ?? [:]
        if transformersFilters {
            context.merge(HFTemplateFilters.requestContext()) { _, filter in filter }
        }
        if let tools {
            context["tools"] = Value.array(orderedTools(tools, evidence: evidence, dropToolNulls: dropToolNulls))
        }
        return (orderingToolCalls(in: messages, request: request, dropToolNulls: dropToolNulls), nil, context)
    }

    // MARK: - Tools

    static func orderedTools(_ tools: [[String: any Sendable]], evidence: Evidence, dropToolNulls: Bool = false) -> [Value] {
        var byName: [String: Value] = [:]
        var repeated: Set<String> = []
        for tool in evidence.tools ?? [] {
            guard let name = declaredName(tool) else { continue }
            if byName.updateValue(tool, forKey: name) != nil { repeated.insert(name) }
        }
        return tools.map { tool in
            let name = stringValue(tool["function"].flatMap(objectMembers)?["name"]) ?? stringValue(tool["name"])
            let order = name.flatMap { repeated.contains($0) ? nil : byName[$0] }
            // The declaration's and its function's own members as sent: the
            // typed decode keeps only OpenAI's fields and the generic path
            // drops `strict`, which Transformers renders.
            return overlay(tool, order: order.map(wrappedDeclaration), restoringLevels: 2, dropToolNulls: dropToolNulls)
        }
    }

    /// `tools`, the declarations the request offers after the provider's
    /// preparation, each as the body sent it (`Evidence.declarations`),
    /// found by its name. A declaration whose name the body does not hold
    /// exactly once renders as prepared. Nil when the body's declarations
    /// were not read.
    static func declaredTools(_ tools: [[String: any Sendable]], evidence: Evidence) -> [Value]? {
        guard let declarations = evidence.declarations else { return nil }
        var byName: [String: Value] = [:]
        var repeated: Set<String> = []
        for declaration in declarations {
            guard let name = declaredName(declaration) else { continue }
            if byName.updateValue(declaration, forKey: name) != nil { repeated.insert(name) }
        }
        var sorted = 0
        let rendered = tools.map { tool in
            let name = stringValue(tool["function"].flatMap(objectMembers)?["name"]) ?? stringValue(tool["name"])
            if let name, !repeated.contains(name), let sent = byName[name] { return sent }
            sorted += 1
            return overlay(sanitizeForJinja(tool) ?? tool, order: nil)
        }
        if sorted > 0 { logSortedDeclarations(sorted, of: tools.count) }
        return rendered
    }

    private static let logger = ProviderLogger(
        subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "template-json")

    /// A caller-JSON family rendered `count` of its `total` declarations
    /// sorted by key, without the request's own member order.
    private static func logSortedDeclarations(_ count: Int, of total: Int) {
        logger.info("tool declarations rendered with sorted keys, not the request's member order: \(count) of \(total)")
    }

    private static func declaredName(_ tool: Value) -> String? {
        guard case .object(let members) = tool else { return nil }
        if case .object(let function)? = members["function"], case .string(let name)? = function["name"] {
            return name
        }
        if case .string(let name)? = members["name"] { return name }
        return nil
    }

    /// The provider renders a flat declaration (`{name, parameters}`) in the
    /// OpenAI wrapper; its members then order the wrapper's `function`.
    private static func wrappedDeclaration(_ tool: Value) -> Value {
        guard case .object(let members) = tool, members["function"] == nil else { return tool }
        return .object(["type": .string("function"), "function": tool])
    }

    // MARK: - Tool calls

    /// Each call's arguments ordered by its own `function.arguments` string,
    /// found by call ID, or by position among calls of the same name when IDs
    /// repeat or are missing.
    static func orderingToolCalls(
        in messages: [[String: any Sendable]], request: OpenAIChatCompletionRequest, dropToolNulls: Bool = false
    ) -> [[String: any Sendable]] {
        let sent = request.messages.flatMap { $0.toolCalls ?? [] }
        guard !sent.isEmpty else { return messages }
        var byID: [String: String] = [:]
        var repeatedIDs: Set<String> = []
        var byName: [String: [String]] = [:]
        for call in sent {
            if !call.id.isEmpty, byID.updateValue(call.function.arguments, forKey: call.id) != nil {
                repeatedIDs.insert(call.id)
            }
            byName[call.function.name, default: []].append(call.function.arguments)
        }
        var seenByName: [String: Int] = [:]
        return messages.map { message in
            guard let calls = message["tool_calls"].flatMap(arrayItems), !calls.isEmpty else { return message }
            var ordered = message
            ordered["tool_calls"] = Value.array(calls.map { call -> Value in
                guard let members = objectMembers(call),
                    let function = members["function"].flatMap(objectMembers)
                else { return overlay(call, order: nil) }
                let id = stringValue(members["id"]) ?? ""
                let name = stringValue(function["name"]) ?? ""
                let index = seenByName[name, default: 0]
                seenByName[name] = index + 1
                let raw = (!id.isEmpty && !repeatedIDs.contains(id) ? byID[id] : nil)
                    ?? byName[name].flatMap { index < $0.count ? $0[index] : nil }
                let arguments = raw.flatMap { try? NemotronSuperOrderedJSON.parse($0) }
                let argumentOrder: Value? = if case .object? = arguments { arguments } else { nil }
                // OpenAI's member order for the call itself; templates read
                // its members by name.
                let order = Value.object([
                    "id": .undefined, "type": .undefined,
                    "function": .object(["name": .undefined, "arguments": argumentOrder ?? .undefined]),
                ])
                return overlay(call, order: order, dropToolNulls: dropToolNulls)
            })
            return ordered
        }
    }

    // MARK: - Overlay

    /// Apply the shared coordinator policy to the ordering evidence once,
    /// including members restored wholesale. Compact arrays before zipping
    /// so each remaining value still gets its own original member order.
    private static func withoutNulls(_ value: Value) -> Value {
        switch value {
        case .object(let members):
            var result = OrderedDictionary<String, Value>()
            for (key, child) in members where child != .null { result[key] = withoutNulls(child) }
            return .object(result)
        case .array(let items): return .array(items.filter { $0 != .null }.map(withoutNulls))
        default: return value
        }
    }

    /// `value` (the normalized content) as a `Jinja.Value`, ordered and
    /// typed by `order` (the request's JSON) where the two agree. In the
    /// outermost `restoringLevels` objects a member only the request has is
    /// restored as sent.
    static func overlay(_ value: Any, order: Value?, restoringLevels: Int = 0, dropToolNulls: Bool = false) -> Value {
        let order = dropToolNulls ? order.map(withoutNulls) : order
        if let members = objectMembers(value) {
            guard case .object(let sent)? = order else { return sortedObject(members) }
            var result = OrderedDictionary<String, Value>()
            for (key, sentValue) in sent {
                if let content = members[key] {
                    result[key] = overlay(content, order: sentValue, restoringLevels: restoringLevels - 1)
                } else if sentValue == .null || restoringLevels > 0 {
                    result[key] = sentValue
                }
            }
            for key in members.keys.sorted() where result[key] == nil {
                result[key] = overlay(members[key]!, order: nil)
            }
            return .object(result)
        }
        if let items = arrayItems(value) {
            guard case .array(let sent)? = order else { return .array(items.map { overlay($0, order: nil) }) }
            if items.count == sent.count {
                return .array(zip(items, sent).map { overlay($0, order: $1) })
            }
            // The sanitizer dropped the request's null items: put them back.
            guard items.count == sent.count(where: { $0 != .null }) else {
                return .array(items.map { overlay($0, order: nil) })
            }
            var remaining = items[...]
            return .array(sent.map { sentItem in
                sentItem == .null ? .null : overlay(remaining.removeFirst(), order: sentItem)
            })
        }
        let scalar = scalarValue(value)
        if let order, sameScalar(scalar, order) { return order }
        return scalar
    }

    private static func objectMembers(_ value: Any) -> [String: Any]? {
        if let dictionary = value as? [String: any Sendable] { return dictionary }
        if let dictionary = value as? [String: Any] { return dictionary }
        if case .object(let members)? = value as? Value {
            return Dictionary(uniqueKeysWithValues: members.map { ($0.key, $0.value as Any) })
        }
        return nil
    }

    private static func arrayItems(_ value: Any) -> [Any]? {
        if case .array(let items)? = value as? Value { return items }
        if value is String { return nil }
        return value as? [Any]
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if case .string(let text)? = value as? Value { return text }
        return nil
    }

    /// `Jinja.Value(any:)`'s ordering for content the request did not send.
    private static func sortedObject(_ members: [String: Any]) -> Value {
        var result = OrderedDictionary<String, Value>()
        for key in members.keys.sorted() { result[key] = overlay(members[key]!, order: nil) }
        return .object(result)
    }

    /// `Jinja.Value(any:)` for a leaf, with JSON nulls as `.null`.
    private static func scalarValue(_ value: Any) -> Value {
        if let value = value as? Value { return value }
        if let converted = try? Value(any: value) { return converted }
        if value is NSNull || isJSONNull(value) { return .null }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let wrapped = mirror.children.first else { return .null }
            return overlay(wrapped.value, order: nil)
        }
        return .string("\(value)")
    }

    /// A normalized leaf the request sent as `order`: equal numbers of either
    /// kind, a Boolean bridged to an integer, or equal text.
    private static func sameScalar(_ value: Value, _ order: Value) -> Bool {
        switch (value, order) {
        case (.int(let lhs), .int(let rhs)): lhs == rhs
        case (.int(let lhs), .double(let rhs)): Double(lhs) == rhs
        case (.double(let lhs), .int(let rhs)): lhs == Double(rhs)
        case (.double(let lhs), .double(let rhs)): lhs == rhs || (lhs.isNaN && rhs.isNaN)
        case (.boolean(let lhs), .boolean(let rhs)): lhs == rhs
        case (.int(let lhs), .boolean(let rhs)): lhs == (rhs ? 1 : 0)
        case (.string(let lhs), .string(let rhs)): lhs == rhs
        case (.null, .null): true
        default: false
        }
    }

    private static func isJSONNull(_ value: Any) -> Bool {
        String(describing: type(of: value)) == "JSONNull"
            || String(reflecting: type(of: value)).contains("JSONNull")
    }
}
