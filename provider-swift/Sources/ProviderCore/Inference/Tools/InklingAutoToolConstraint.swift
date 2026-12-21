// Copyright © 2026 Eigen Labs.
//
// `tool_choice` `auto` for Inkling 2 (`inkling2_loop`), held in the sampler:
// the model still chooses whether to think, answer or call, but a call can
// only name a declared function and write one JSON body
// `{"name": NAME, "args": {...}}` of that function's compiled schema.
// Thoughts and answers are free spans, watched only for the message tokens
// that end them. The channel lexer and the shared validator still check every
// call before it leaves (`Inkling2OutputChannels`, `InklingAutoCallCheck`).

import Foundation
import MLXLMCommon
import MLXLMServer

/// The process switch and admission of Inkling 2's `auto` tool grammar.
///
/// Without it an `auto` call is sampled freely and checked after the fact: a
/// frame that does not parse, an undeclared function or arguments its schema
/// refuses are refused before the response starts (`InklingAutoCallCheck`) and
/// returned as generated after. Under the grammar the model can only write
/// calls that validate.
///
/// It applies to an Inkling 2 request that declares tools with `tool_choice`
/// `auto`, on one Mac's engine that runs token constraints. A request it
/// declines (a schema outside the compiled subset, an unrecognized prompt
/// boundary or vocabulary, media, `logprobs`, a JSON `response_format`, a Mac
/// with a thought budget, a cluster pair or a native-tracked engine) is served
/// exactly as before, never refused.
///
/// A token constraint keeps its row from drafting outside free spans. Inkling
/// 2's other rows keep drafting beside it: its recurrent target decodes a row
/// that cannot draft beside the rows that do. With the grammar on, its
/// thoughts and answers draft too: the slot factory turns constraint spans on
/// for the served Inkling 2 builds (`SDKFeatureDefaults.inklingGrammarSpansBuilds`).
///
/// `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR`: on by default (unset or any other
/// value); `0`, `off`, `false` or `no` (trimmed, any letter case) samples
/// `auto` calls freely, as 0.10.22 did. Read once per process.
enum InklingAutoToolGrammar {
    static let environmentKey = "DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    private static let logger = ProviderLogger(
        subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "inkling-auto-tool-grammar")

    static func isEnabled(_ value: String?) -> Bool {
        guard let word = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return true }
        return !["0", "off", "false", "no"].contains(word)
    }

    /// Cheap pre-check before the engine is asked whether it runs constraints:
    /// the switch, Inkling 2, and `auto` with declared tools.
    static func isCandidate(prepared: ToolChoicePromptPolicy.Prepared, modelType: String?,
                            enabled: Bool = enabled) -> Bool {
        enabled && Inkling2PromptContract.applies(modelType: modelType) && prepared.mode == .auto
            && prepared.tools?.isEmpty == false
    }

    /// The constraint for a candidate request, or nil (today's unconstrained
    /// calls). `runsTokenConstraints`: the slot's engine samples under one
    /// (not a cluster pair, not a native-tracked engine).
    static func constraint(
        prepared: ToolChoicePromptPolicy.Prepared,
        request: OpenAIChatCompletionRequest,
        tokenizer: TokenizerHandle,
        maxTokens: Int,
        stopTokenIDs: Set<Int>,
        promptTokens: [Int]?,
        logprobs: Bool,
        runsTokenConstraints: Bool,
        thoughtBudget: Bool = InklingThoughtBudget.current != nil,
        freeArguments: Bool = InklingAutoToolFreeArguments.enabled,
        widens: Bool = InklingAutoToolWiden.enabled,
        bounds: Bool = InklingAutoToolBounds.enabled
    ) -> InklingAutoToolConstraint? {
        guard runsTokenConstraints else { return declined(.engine) }
        guard !MediaIngest.hasMedia(request) else { return nil }
        // Constrained positions would leave masked logprobs; such a row keeps today's output.
        guard !logprobs else { return nil }
        guard prepared.responseFormat == nil, request.responseFormat?.requiresJSONOutput != true else {
            return nil
        }
        // The budget ends a thought through the loop exit, which a constrained
        // row does not take (`GenerationLoopGuardPolicy`).
        guard !thoughtBudget else { return nil }
        // One function outside the subset declines the whole list unless it
        // may be widened into the subset (`InklingAutoToolWiden`) or keep only
        // its declared name (`InklingAutoToolFreeArguments`).
        let tools: [CompiledToolSchema]
        var freed = false, widened = false, bounded = false
        let plan = InklingAutoCallCheck.grammarPlan(prepared, allowFree: freeArguments)
        if prepared.checksEveryInklingCall && plan == nil { return declined(.schema) }
        let original = plan?.typed
        let open = InklingAutoToolFreeArguments.namesOnly(plan?.free ?? [])
        let exact: [CompiledToolSchema]?
        if let original, original.isEmpty {
            exact = []
        } else if let original {
            exact = try? ToolConstraintSchemaCompiler.compile(tools: original, mode: .auto)
        } else {
            exact = prepared.compiledTools
        }
        if let compiled = exact, !compiled.isEmpty || !open.isEmpty {
            tools = compiled + open
            freed = !open.isEmpty
        } else if freeArguments || widens || bounds,
                  let split = InklingAutoToolFreeArguments.split(original ?? prepared.tools, widens: widens,
                                                                 freesArguments: freeArguments, bounds: bounds) {
            tools = split.compiled + InklingAutoToolFreeArguments.namesOnly(split.free) + open
            freed = !split.free.isEmpty || !open.isEmpty
            widened = split.widened > 0
            bounded = split.bounded > 0
        } else {
            return declined(.schema)
        }
        guard let promptTokens, !promptTokens.isEmpty,
              let start = InklingAutoToolConstraint.Start(promptTail: tokenizer.inner.decode(
                  tokenIds: Array(promptTokens.suffix(8)), skipSpecialTokens: false)) else {
            return declined(.promptBoundary)
        }
        // As forced calls: the call body ends at `<|end_message|>`, which never
        // ends the request; only the body's delegate reads it as its terminator.
        let profile = JSONAnswerProfile.inkling2Arguments
        guard let vocabulary = try? JSONAnswerVocabulary.cached(for: tokenizer, profile: profile,
            stopTokenIDs: stopTokenIDs.union(profile.answerEOS.map(\.id))) else {
            return declined(.vocabulary)
        }
        guard let constraint = try? InklingAutoToolConstraint(tools: tools,
            allowsParallel: prepared.allowsParallelCalls, tokenizer: tokenizer.inner, vocabulary: vocabulary,
            requestStopTokenIDs: stopTokenIDs, maxTokens: maxTokens, start: start) else {
            return declined(.framing)
        }
        if bounded { servedBounded() }
        if widened { servedWidened() }
        if freed { servedNamesOnly() }
        return constraint
    }

    /// Logs one notice line per request whose functions' integer ranges are
    /// held as choices (`InklingAutoToolBounds`): never which functions,
    /// schemas or arguments.
    static func servedBounded() {
        servedBounded(to: logger)
    }

    static func servedBounded(to logger: ProviderLogger) {
        logger.notice(.inklingAutoGrammarBounded)
    }

    /// Logs one notice line per request whose functions outside the subset are
    /// held to a widened schema: never which functions, schemas or arguments.
    static func servedWidened() {
        servedWidened(to: logger)
    }

    static func servedWidened(to logger: ProviderLogger) {
        logger.notice(.inklingAutoGrammarWidened)
    }

    /// Logs one notice line per request whose functions outside the subset keep
    /// only their declared names: never which functions, schemas or arguments.
    static func servedNamesOnly() {
        servedNamesOnly(to: logger)
    }

    static func servedNamesOnly(to logger: ProviderLogger) {
        logger.notice(.inklingAutoGrammarFreeArguments)
    }

    /// Why a candidate request is served unconstrained, for the grammar's own
    /// gaps. Each reason has its own fixed public line
    /// (`ProviderOperationalMessage`): never names, schemas, prompt content or
    /// token IDs. A request's own options (media, `logprobs`, a JSON
    /// `response_format`) and this Mac's thought budget decline without a line.
    enum Decline: CaseIterable, Sendable {
        case engine, schema, promptBoundary, vocabulary, framing

        var message: ProviderOperationalMessage {
            switch self {
            case .engine: .inklingAutoGrammarDeclinedEngine
            case .schema: .inklingAutoGrammarDeclinedSchema
            case .promptBoundary: .inklingAutoGrammarDeclinedPromptBoundary
            case .vocabulary: .inklingAutoGrammarDeclinedVocabulary
            case .framing: .inklingAutoGrammarDeclinedFraming
            }
        }
    }

    /// Logs one notice line per declined request, which unified logging keeps
    /// on disk, so declines can be counted after the fact.
    static func declined(_ reason: Decline) -> InklingAutoToolConstraint? {
        declined(reason, to: logger)
    }

    static func declined(_ reason: Decline, to logger: ProviderLogger) -> InklingAutoToolConstraint? {
        logger.notice(reason.message)
        return nil
    }
}

/// Inkling 2 `auto` calls to a function whose schema is outside the compiled
/// subset, held to its declared name only: its body is the same
/// `{"name": NAME, "args": ...}` as every call's, with `args` any JSON object
/// (an open object: any keys, any values), so the call always parses and its
/// arguments are checked as without the grammar (`InklingAutoCallCheck` before
/// the response starts, as generated after). The other functions keep their
/// schema grammar. Without it, one such function declines the whole request
/// (`InklingAutoToolGrammar.Decline.schema`), every name included.
///
/// `DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS`: off unless `1`, `on`, `true`
/// or `yes` (trimmed, any letter case). Read once per process.
enum InklingAutoToolFreeArguments {
    static let environmentKey = "DARKBLOOM_INKLING_AUTO_TOOL_FREE_ARGUMENTS"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    /// Any JSON object: the grammar's open object (`FlintJSONGrammar`).
    static let anyObjectArguments = ToolValueSchema.object(properties: [], allowsAdditional: true, nullable: false)

    static func isEnabled(_ value: String?) -> Bool {
        guard let word = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["1", "on", "true", "yes"].contains(word)
    }

    /// A tool list that does not compile as a whole, split per function: one
    /// that compiles as written; else, with `bounds`, its declaration with each
    /// bounded integer range held as an `enum` (`InklingAutoToolBounds`), if
    /// that compiles exactly; else, with `widens`, the bounds-held declaration
    /// widened (`InklingAutoToolWiden`; counted both bounded and widened), else
    /// the declaration as written widened; else, with `freesArguments`, its
    /// name alone. Should the held ranges keep the list from compiling
    /// together, it is split again without `bounds`.
    /// The compiled and widened ones compile together, so the list's own bounds
    /// still hold. Nil when no single function is the cause (the list's bounds,
    /// an invalid or repeated name) or one can be neither widened nor freed:
    /// the request still declines.
    static func split(_ tools: [OpenAITool]?, widens: Bool = false, freesArguments: Bool = true,
                      bounds: Bool = false)
        -> (compiled: [CompiledToolSchema], free: [String], widened: Int, bounded: Int)? {
        guard let tools, !tools.isEmpty, tools.count <= ToolConstraintSchemaCompiler.maxTools else { return nil }
        var names = Set<String>()
        var kept: [OpenAITool] = []
        var free: [String] = []
        var widened = 0, bounded = 0
        for tool in tools {
            let name = tool.function.name
            guard tool.type == "function", ToolChoicePromptPolicy.isValidFunctionName(name),
                  names.insert(name).inserted else { return nil }
            let held = bounds ? InklingAutoToolBounds.rewritten(tool) : nil
            if (try? ToolConstraintSchemaCompiler.compile(tools: [tool], mode: .auto)) != nil {
                kept.append(tool)
            } else if let held, (try? InklingAutoToolBounds.compiling { try ToolConstraintSchemaCompiler.compile(
                          tools: [held], mode: .auto) }) != nil {
                kept.append(held)
                bounded += 1
            } else if widens, let held,
                      let rewritten = InklingAutoToolBounds.compiling({ InklingAutoToolWiden.widened(held) }) {
                kept.append(rewritten)
                widened += 1
                bounded += 1
            } else if widens, let rewritten = InklingAutoToolWiden.widened(tool) {
                kept.append(rewritten)
                widened += 1
            } else if freesArguments {
                free.append(name)
            } else {
                return nil
            }
        }
        guard !free.isEmpty || widened > 0 || bounded > 0 else { return nil }
        guard !kept.isEmpty else { return ([], free, widened, bounded) }
        let compiled: [CompiledToolSchema]?
        if bounded > 0 {
            compiled = try? InklingAutoToolBounds.compiling {
                try ToolConstraintSchemaCompiler.compile(tools: kept, mode: .auto)
            }
        } else {
            compiled = try? ToolConstraintSchemaCompiler.compile(tools: kept, mode: .auto)
        }
        guard let compiled else {
            // Held ranges can take the whole list past the grammar's limits:
            // it is then split as with the switch off.
            return bounded > 0 ? split(tools, widens: widens, freesArguments: freesArguments) : nil
        }
        return (compiled, free, widened, bounded)
    }

    /// The freed functions, each with any JSON object as its arguments.
    static func namesOnly(_ names: [String]) -> [CompiledToolSchema] {
        names.map { CompiledToolSchema(name: $0, parameters: anyObjectArguments) }
    }
}

/// Inkling 2 `auto` calls to a function whose integer arguments declare a
/// bounded range are held to that range in the grammar: each `integer` schema
/// with a finite lower AND upper bound (`minimum` / `exclusiveMinimum`,
/// `maximum` / `exclusiveMaximum`; numeric or draft-4 boolean exclusives;
/// fractional bounds round inward) is compiled as an `enum` of the range's
/// integers, which the subset spells exactly, so a value out of the range can
/// never be sampled and every value in it can. Schemas are read where they
/// hold schemas (`schemaKeywords`, `schemaListKeywords`, `schemaMapKeywords`),
/// never inside `enum`, `const`, `default` or `examples`. Only the declaration
/// the grammar is compiled from changes: the prompt shows the tool as declared,
/// and no argument is ever rewritten. Left as declared: a range of more than
/// `maxChoices` integers, a one-sided bound, a bound on a `number`, an
/// `integer` with `multipleOf`, `enum` or `const`, an empty range, and every
/// function that already lists an `enum` longer than the compiler's own limit
/// (so the larger limit these compiles run under admits only the ranges this
/// rule wrote). The widen path (`InklingAutoToolWiden`) may still drop those
/// bounds; such a call is checked against the declaration as sent only until
/// the response starts (`InklingAutoCallCheck`) and leaves as generated after.
/// Should the held ranges take the whole list past the grammar's limits, the
/// list is split again as with this switch off.
///
/// `DARKBLOOM_INKLING_AUTO_TOOL_BOUNDS`: off unless `1`, `on`, `true` or `yes`
/// (trimmed, any letter case). Read once per process.
enum InklingAutoToolBounds {
    static let environmentKey = "DARKBLOOM_INKLING_AUTO_TOOL_BOUNDS"
    static let enabled = InklingAutoToolWiden.isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    /// The widest range held as choices, and the enum limit its compiles run
    /// under (`ToolConstraintSchemaCompiler.enumValuesLimit`).
    static let maxChoices = 1024

    /// The keywords whose value is one schema (or, for `items`, a list of them),
    /// a list of schemas, or a map of names to schemas.
    static let schemaKeywords: Set<String> = ["items", "additionalProperties", "not", "if", "then", "else", "contains"]
    static let schemaListKeywords: Set<String> = ["anyOf", "oneOf", "allOf", "prefixItems"]
    static let schemaMapKeywords: Set<String> = ["properties", "patternProperties", "$defs", "definitions"]

    /// `body`, compiling with this rule's enum limit. Every other compile keeps
    /// the compiler's own (`ToolConstraintSchemaCompiler.maxEnumValues`).
    static func compiling<T>(_ body: () throws -> T) rethrows -> T {
        try ToolConstraintSchemaCompiler.$enumValuesLimit.withValue(maxChoices, operation: body)
    }

    /// The declaration with each bounded integer range as an `enum`, or nil
    /// when it declares none or already lists a longer `enum` than the
    /// compiler's own limit.
    static func rewritten(_ tool: OpenAITool) -> OpenAITool? {
        guard let parameters = tool.function.parameters, !listsLongEnum(parameters) else { return nil }
        var changed = false
        let held = rewritten(parameters, changed: &changed)
        guard changed else { return nil }
        var candidate = tool
        candidate.function.parameters = held
        return candidate
    }

    /// The SDK's JSON value (`OpenAITool.function.parameters`), named in full:
    /// in this module a bare `JSONValue` is ProviderCore's own wire type.
    static func rewritten(_ schema: MLXLMCommon.JSONValue, changed: inout Bool) -> MLXLMCommon.JSONValue {
        guard case .object(var fields) = schema else { return schema }
        for (key, child) in fields {
            if schemaKeywords.contains(key) || schemaListKeywords.contains(key) {
                if case .array(let items) = child {
                    fields[key] = .array(items.map { rewritten($0, changed: &changed) })
                } else {
                    fields[key] = rewritten(child, changed: &changed)
                }
            } else if schemaMapKeywords.contains(key), case .object(var members) = child {
                for (name, member) in members { members[name] = rewritten(member, changed: &changed) }
                fields[key] = .object(members)
            }
        }
        if let values = choices(fields) {
            for key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"] { fields[key] = nil }
            fields["enum"] = .array(values)
            changed = true
        }
        return .object(fields)
    }

    /// Whether an `enum` anywhere in `value` lists more values than the
    /// compiler's own limit.
    static func listsLongEnum(_ value: MLXLMCommon.JSONValue) -> Bool {
        switch value {
        case .object(let fields):
            if case .array(let values)? = fields["enum"], values.count > ToolConstraintSchemaCompiler.maxEnumValues {
                return true
            }
            return fields.values.contains { listsLongEnum($0) }
        case .array(let items):
            return items.contains { listsLongEnum($0) }
        default:
            return false
        }
    }

    /// The range's integers (and `null` when the type allows it), or nil when
    /// the node is not a bounded integer this rule holds.
    static func choices(_ fields: [String: MLXLMCommon.JSONValue]) -> [MLXLMCommon.JSONValue]? {
        var nullable = false
        switch fields["type"] {
        case .string("integer")?:
            break
        case .array(let types)? where types.contains(.string("integer"))
            && types.allSatisfy({ $0 == .string("integer") || $0 == .string("null") }):
            nullable = types.contains(.string("null"))
        default:
            return nil
        }
        guard fields["enum"] == nil, fields["const"] == nil, fields["multipleOf"] == nil,
              let low = lowerBound(fields), let high = upperBound(fields),
              low <= high, high - low < maxChoices else { return nil }
        return (low ... high).map { MLXLMCommon.JSONValue.int($0) } + (nullable ? [.null] : [])
    }

    private static let limit = 9_007_199_254_740_991.0

    private static func number(_ value: MLXLMCommon.JSONValue?) -> Double? {
        switch value {
        case .int(let integer)?: Double(integer)
        case .double(let double)? where double.isFinite: double
        default: nil
        }
    }

    /// The least integer the bounds admit: `x >= m` gives ceil(m), `x > e` gives floor(e) + 1.
    static func lowerBound(_ fields: [String: MLXLMCommon.JSONValue]) -> Int? {
        var low: Double?
        if let minimum = number(fields["minimum"]) {
            if case .bool(true)? = fields["exclusiveMinimum"] { low = minimum.rounded(.down) + 1 }
            else { low = minimum.rounded(.up) }
        }
        if let exclusive = number(fields["exclusiveMinimum"]) {
            let bound = exclusive.rounded(.down) + 1
            low = max(low ?? bound, bound)
        }
        guard let low, abs(low) <= limit else { return nil }
        return Int(low)
    }

    /// The greatest integer the bounds admit: `x <= m` gives floor(m), `x < e` gives ceil(e) - 1.
    static func upperBound(_ fields: [String: MLXLMCommon.JSONValue]) -> Int? {
        var high: Double?
        if let maximum = number(fields["maximum"]) {
            if case .bool(true)? = fields["exclusiveMaximum"] { high = maximum.rounded(.up) - 1 }
            else { high = maximum.rounded(.down) }
        }
        if let exclusive = number(fields["exclusiveMaximum"]) {
            let bound = exclusive.rounded(.up) - 1
            high = min(high ?? bound, bound)
        }
        guard let high, abs(high) <= limit else { return nil }
        return Int(high)
    }
}

/// Inkling 2 `auto` calls to a function whose schema is outside the compiled
/// subset, held to that schema widened into the subset (`ResponseSchemaRewrite`):
/// exactly where the rewrite can, else without the value assertions the subset
/// cannot spell (`pattern`, `format`, string lengths, numeric bounds,
/// `uniqueItems`, …), so its structure, types, enums and required keys are
/// still held and its name too. A dropped assertion is left to the model and
/// checked as without the grammar (`InklingAutoCallCheck`, against the
/// declaration as sent). The rewrite is GPT-OSS's `auto` one
/// (`GPTOSSAutoToolGrammar.widenedArguments`), kept as a declaration so the
/// list compiles together. A function it cannot widen (a wider `anyOf`, an
/// allow-all `{}`, …) keeps only its name with `InklingAutoToolFreeArguments`,
/// else declines the whole request as before.
///
/// `DARKBLOOM_INKLING_AUTO_TOOL_WIDEN`: off unless `1`, `on`, `true` or `yes`
/// (trimmed, any letter case). Read once per process.
enum InklingAutoToolWiden {
    static let environmentKey = "DARKBLOOM_INKLING_AUTO_TOOL_WIDEN"
    static let enabled = isEnabled(ProcessInfo.processInfo.environment[environmentKey])

    static func isEnabled(_ value: String?) -> Bool {
        guard let word = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return ["1", "on", "true", "yes"].contains(word)
    }

    /// The declaration with its parameters widened into the subset, or nil
    /// when the rewrite, the explicit-type check or the compiler refuses.
    static func widened(_ tool: OpenAITool) -> OpenAITool? {
        guard let parameters = tool.function.parameters else { return nil }
        let unrepaired = GPTOSSAutoToolGrammar.withoutUnionRepair(parameters, depth: 0, unwraps: 0)
        for relaxing in [false, true] {
            guard let rewritten = ResponseSchemaRewrite.subset(unrepaired, relaxingAssertions: relaxing) else { continue }
            var candidate = tool
            candidate.function.parameters = rewritten
            if (try? ToolConstraintSchemaCompiler.compile(tools: [candidate], mode: .auto)) != nil,
               (try? ToolConstraintSchemaCompiler.requireExplicitResponseTypes(rewritten, path: "parameters")) != nil {
                return candidate
            }
        }
        return nil
    }
}

/// Token automaton of one Inkling 2 `auto` response. Between messages the
/// request's stop tokens may end the output, or `<|message_model|>` opens a
/// message: a thought (`<|content_thinking|>`, at most one, before any call
/// or answer), an answer (`<|content_text|>`), or a declared function's name
/// and `<|content_invoke_tool_json|>`, whose body is delegated to a
/// `JSONAnswerConstraint` of `{"name": NAME, "args": <the function's compiled
/// schema>}` that admits `<|end_message|>` only once the object is complete
/// (a function freed by `InklingAutoToolFreeArguments` has any JSON object as
/// its schema).
/// Thoughts and answers are free text that ends at `<|end_message|>` or a stop
/// token and never spells a message token as text. An answer that opens with
/// a declared name may turn into that call with `<|content_invoke_tool_json|>`
/// (the lexer reads it so, `Inkling2OutputChannels.readsCallOpeningAnswer`);
/// no other name can. After a call: another call or an answer when parallel
/// calls are allowed, else only the end of the output. No text call, tool
/// error, image or XML message opens. A call opens only with room for its
/// header, `argumentsAllowance` tokens of arguments and its ends; a call cut by
/// the budget is never completed or repaired. Should the interned states run
/// out, the rest of the output is released (`releasedState`): every piece, the
/// message tokens and the stops, checked after the fact as without the grammar.
final class InklingAutoToolConstraint: CBv2FreeSpanTokenConstraint, @unchecked Sendable {
    static let argumentsAllowance = InklingForcedToolConstraint.argumentsAllowance
    static let maximumCalls = InklingForcedToolConstraint.maximumCalls
    static let defaultMaximumStates = InklingForcedToolConstraint.maximumStates
    /// After resource exhaustion every later token is free (`released`).
    static let releasedState = Int.max
    private static let maximumTokenSets = 4

    /// Where the rendered prompt leaves the output.
    enum Start: Equatable, Sendable {
        /// Between messages: the prompt ends with `<|end_message|>`.
        case boundary
        /// At an open model message's header: `<|message_model|>`.
        case header
        /// Inside an open answer, `<|message_model|><|content_text|>`
        /// (`Inkling2AnswerPrefill`).
        case answer

        static let contentTextText = "<|content_text|>"

        init?(promptTail tail: String) {
            if tail.hasSuffix(InklingCallFraming.messageModelText + Self.contentTextText) {
                self = .answer
            } else if tail.hasSuffix(InklingCallFraming.messageModelText) {
                self = .header
            } else if tail.hasSuffix(InklingCallFraming.endMessageText) {
                self = .boundary
            } else {
                return nil
            }
        }
    }

    private enum Phase: Hashable {
        /// Between messages: `calls` made so far, and whether a thought may no
        /// longer open.
        case boundary(calls: Int, thought: Bool)
        /// After `<|message_model|>`.
        case header(calls: Int, thought: Bool)
        /// The suffix of the thought that still starts a message spelling.
        case thought(window: [UInt8])
        /// An answer: its window, as a thought's, and while every token so far
        /// is a declared call header's, the header trie node it reached.
        case answer(calls: Int, window: [UInt8], node: Int?)
        case callHeader(calls: Int, node: Int)
        case arguments(calls: Int, tool: Int, state: Int)
    }

    private struct CallHeaderNode {
        var next: [Int: Int] = [:]
        /// Set where a declared function's whole header ends.
        var tool: Int?
    }

    let mode = CBv2TokenConstraintMode.auto
    let maxTokens: Int
    let initialState = 0
    let fallbackTokenID: Int
    let allowsParallel: Bool
    /// Output a call needs from its header on: the longest header, the
    /// arguments allowance, its `<|end_message|>` and the end of sampling.
    let callReserve: Int
    /// Output a call an answer opens needs from `<|content_invoke_tool_json|>` on.
    let answerCallReserve: Int
    let maximumStates: Int
    private let framing: InklingCallFraming
    private let contentText: Int
    private let vocabulary: JSONAnswerVocabulary
    /// The request's own stop tokens (`<|end_message|>` is not one), ascending.
    private let freeStops: [Int]
    private let freeStopSet: Set<Int>
    private let markers = JSONAnswerProfile.inkling2Arguments.contentMarkers
    private let argumentConstraints: [JSONAnswerConstraint]
    private let callHeaderTrie: [CallHeaderNode]
    private let lock = NSLock()
    private var phases: [Phase]
    private var phaseIndex: [Phase: Int]
    private var freeTokenSets: [(rejected: Set<Int>, tokens: [Int])] = []
    private var releasedMask: [Int]?

    /// `vocabulary`: the `inkling2Arguments` vocabulary whose stops are
    /// `requestStopTokenIDs` and `<|end_message|>`.
    init(tools: [CompiledToolSchema], allowsParallel: Bool, tokenizer: any MLXLMCommon.Tokenizer,
         vocabulary: JSONAnswerVocabulary, requestStopTokenIDs: Set<Int>, maxTokens: Int,
         start: Start = .boundary, maximumStates: Int = InklingAutoToolConstraint.defaultMaximumStates) throws {
        guard maxTokens > 0 else {
            throw ToolConstraintSchemaError.invalid("Inkling auto tool calls require a positive output budget")
        }
        guard !tools.isEmpty, tools.count <= ToolConstraintSchemaCompiler.maxTools,
              tools.allSatisfy({ ToolChoicePromptPolicy.isValidFunctionName($0.name) }) else {
            throw ToolConstraintSchemaError.invalid("Inkling call framing requires valid declared function names")
        }
        let profile = JSONAnswerProfile.inkling2Arguments
        framing = try InklingCallFraming(tokenizer: tokenizer, names: tools.map(\.name),
            firstAddedTokenID: profile.bpeIDs.upperBound)
        let textSpelling = Start.contentTextText
        guard let text = tokenizer.convertTokenToId(textSpelling), text >= profile.bpeIDs.upperBound,
              tokenizer.convertIdToToken(text) == textSpelling,
              tokenizer.encode(text: textSpelling, addSpecialTokens: false) == [text],
              tokenizer.decode(tokenIds: [text], skipSpecialTokens: false) == textSpelling else {
            throw ToolConstraintSchemaError.invalid("Inkling vocabulary does not match its message tokens")
        }
        contentText = text
        let stops = requestStopTokenIDs.subtracting([framing.endMessage])
        guard stops.contains(framing.endOfSampling), stops.isSubset(of: vocabulary.stopTokenIDs),
              vocabulary.answerEOS == [framing.endMessage] else {
            throw ToolConstraintSchemaError.invalid("Inkling auto calls require its end of sampling as a stop token")
        }
        freeStops = stops.filter { vocabulary.pieces.indices.contains($0) }.sorted()
        freeStopSet = Set(freeStops)
        argumentConstraints = try tools.map { tool in
            let body = CompiledToolSchema(name: tool.name, parameters: .object(properties: [
                .init(name: "name", schema: .string(values: [tool.name], nullable: false), required: true),
                .init(name: "args", schema: tool.parameters, required: true),
            ], allowsAdditional: false, nullable: false))
            return try JSONAnswerConstraint(format: JSONAnswerFormat(arguments: body, profile: profile),
                profile: profile, vocabulary: vocabulary, initialPhase: .answer, maxTokens: maxTokens)
        }
        var trie = [CallHeaderNode()]
        for (tool, tokens) in framing.callHeaders.enumerated() {
            var node = 0
            for token in tokens {
                if let child = trie[node].next[token] {
                    node = child
                } else {
                    trie.append(CallHeaderNode())
                    trie[node].next[token] = trie.count - 1
                    node = trie.count - 1
                }
            }
            trie[node].tool = tool
        }
        callHeaderTrie = trie
        self.vocabulary = vocabulary
        self.maxTokens = maxTokens
        self.allowsParallel = allowsParallel
        self.maximumStates = max(1, maximumStates)
        fallbackTokenID = framing.endOfSampling
        let longestHeader = framing.callHeaders.map(\.count).max() ?? 0
        answerCallReserve = 1 + Self.argumentsAllowance + 1 + 1
        callReserve = longestHeader + Self.argumentsAllowance + 1 + 1
        let initial: Phase
        switch start {
        case .boundary: initial = .boundary(calls: 0, thought: false)
        case .header: initial = .header(calls: 0, thought: false)
        case .answer: initial = .answer(calls: 0, window: [], node: 0)
        }
        phases = [initial]
        phaseIndex = [initial: 0]
    }

    func allowedTokenIDs(state: Int, remainingTokens: Int) -> [Int] {
        lock.lock(); defer { lock.unlock() }
        guard remainingTokens > 0 else { return [] }
        if state == Self.releasedState { return released() }
        guard phases.indices.contains(state) else { return [] }
        switch phases[state] {
        case .boundary(let calls, _):
            return opensMessage(calls: calls) ? Self.merged(freeStops, [framing.messageModel]) : freeStops
        case .header(let calls, let thought):
            var allowed = [contentText]
            if calls == 0, !thought { allowed.append(framing.contentThinking) }
            if opensCall(calls: calls, remainingTokens: remainingTokens, reserve: callReserve) {
                allowed += callHeaderTrie[0].next.keys
            }
            return allowed.sorted()
        case .thought(let window):
            return freeTokens(window)
        case .answer(let calls, let window, let node):
            let tokens = freeTokens(window)
            guard let node, endsDeclaredName(node),
                  opensCall(calls: calls, remainingTokens: remainingTokens, reserve: answerCallReserve)
            else { return tokens }
            return Self.merged(tokens, [framing.invokeToolJSON])
        case .callHeader(_, let node):
            return callHeaderTrie[node].next.keys.sorted()
        case .arguments(_, let tool, let inner):
            return argumentConstraints[tool].allowedTokenIDs(state: inner, remainingTokens: remainingTokens)
        }
    }

    /// Thoughts, answers that cannot open a call, call headers and bodies
    /// depend on the budget only through `remainingTokens > 0`; the message
    /// boundary and header (a few ids), and an answer that has spelled a whole
    /// declared name, are recomputed. Interned state ids are never reused.
    func maskCacheKey(state: Int, remainingTokens: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard remainingTokens > 0 else { return nil }
        if state == Self.releasedState { return state }
        guard phases.indices.contains(state) else { return nil }
        switch phases[state] {
        case .boundary, .header:
            return nil
        case .answer(_, _, let node):
            if let node, endsDeclaredName(node) { return nil }
            return state
        case .thought, .callHeader, .arguments:
            return state
        }
    }

    /// `allowedTokenIDs` has no observable effect beyond its result, and
    /// `nextState` interns only host-confirmed tokens.
    var allowsChainedDecode: Bool { true }

    /// A thought, and an answer past any call header, with no partial message
    /// spelling pending: their masks never depend on the budget.
    func isFreeSpan(state: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard phases.indices.contains(state) else { return false }
        switch phases[state] {
        case .thought(let window): return window.isEmpty
        case .answer(_, let window, let node): return window.isEmpty && node == nil
        default: return false
        }
    }

    /// Pure: interns nothing. A piece that starts a message spelling leaves
    /// the free state even when it could still return to it.
    func isFreeSpanContinuation(state: Int, tokenID: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard phases.indices.contains(state) else { return false }
        let window: [UInt8]
        switch phases[state] {
        case .thought(let open): window = open
        case .answer(_, let open, let node):
            guard node == nil else { return false }
            window = open
        default: return false
        }
        guard window.isEmpty, let advanced = advancedWindow(window, tokenID) else { return false }
        return advanced.isEmpty
    }

    func nextState(state: Int, tokenID: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        if state == Self.releasedState {
            return freeStopSet.contains(tokenID) ? -1 : Self.releasedState
        }
        guard phases.indices.contains(state) else { return nil }
        let next: Phase
        switch phases[state] {
        case .boundary(let calls, let thought):
            if freeStopSet.contains(tokenID) { return -1 }
            guard tokenID == framing.messageModel, opensMessage(calls: calls) else { return nil }
            next = .header(calls: calls, thought: thought)
        case .header(let calls, let thought):
            if tokenID == framing.contentThinking {
                guard calls == 0, !thought else { return nil }
                next = .thought(window: [])
            } else if tokenID == contentText {
                next = .answer(calls: calls, window: [], node: 0)
            } else {
                guard canCall(calls: calls), let child = callHeaderTrie[0].next[tokenID] else { return nil }
                next = callHeaderPhase(calls: calls, node: child)
            }
        case .thought(let window):
            if freeStopSet.contains(tokenID) { return -1 }
            if tokenID == framing.endMessage {
                next = .boundary(calls: 0, thought: true)
            } else {
                guard let advanced = advancedWindow(window, tokenID) else { return nil }
                next = .thought(window: advanced)
            }
        case .answer(let calls, let window, let node):
            if freeStopSet.contains(tokenID) { return -1 }
            if tokenID == framing.endMessage {
                next = .boundary(calls: calls, thought: true)
            } else if tokenID == framing.invokeToolJSON {
                guard let node, canCall(calls: calls), let child = callHeaderTrie[node].next[tokenID],
                      let tool = callHeaderTrie[child].tool else { return nil }
                next = .arguments(calls: calls, tool: tool, state: argumentConstraints[tool].initialState)
            } else {
                guard let advanced = advancedWindow(window, tokenID) else { return nil }
                next = .answer(calls: calls, window: advanced,
                               node: node.flatMap { callHeaderTrie[$0].next[tokenID] })
            }
        case .callHeader(let calls, let node):
            guard let child = callHeaderTrie[node].next[tokenID] else { return nil }
            next = callHeaderPhase(calls: calls, node: child)
        case .arguments(let calls, let tool, let inner):
            guard let advanced = argumentConstraints[tool].nextState(state: inner, tokenID: tokenID) else {
                return nil
            }
            if advanced == -1 {
                // The delegate's only terminator is `<|end_message|>`.
                guard tokenID == framing.endMessage else { return nil }
                next = .boundary(calls: calls + 1, thought: true)
            } else {
                next = .arguments(calls: calls, tool: tool, state: advanced)
            }
        }
        if let known = phaseIndex[next] { return known }
        guard phases.count < maximumStates else { return Self.releasedState }
        phases.append(next)
        phaseIndex[next] = phases.count - 1
        return phases.count - 1
    }

    var cachedStateCount: Int { lock.lock(); defer { lock.unlock() }; return phases.count }

    /// After a call, only parallel calls let another message open.
    private func opensMessage(calls: Int) -> Bool { calls == 0 || allowsParallel }

    private func canCall(calls: Int) -> Bool {
        opensMessage(calls: calls) && calls < Self.maximumCalls
    }

    private func opensCall(calls: Int, remainingTokens: Int, reserve: Int) -> Bool {
        canCall(calls: calls) && remainingTokens >= reserve
    }

    /// The node ends a declared function's name: its header goes on with
    /// `<|content_invoke_tool_json|>` alone.
    private func endsDeclaredName(_ node: Int) -> Bool {
        guard let child = callHeaderTrie[node].next[framing.invokeToolJSON] else { return false }
        return callHeaderTrie[child].tool != nil
    }

    private func callHeaderPhase(calls: Int, node: Int) -> Phase {
        if let tool = callHeaderTrie[node].tool {
            return .arguments(calls: calls, tool: tool, state: argumentConstraints[tool].initialState)
        }
        return .callHeader(calls: calls, node: node)
    }

    /// Thought and answer tokens: every piece except one that would complete
    /// a message spelling (only pieces holding a marker's final byte can),
    /// `<|end_message|>` and the request's stops.
    private func freeTokens(_ window: [UInt8]) -> [Int] {
        let rejected = Set(vocabulary.reasoningSensitive.filter { advance(window, vocabulary.pieces[$0]) == nil })
        if let index = freeTokenSets.firstIndex(where: { $0.rejected == rejected }) {
            let entry = freeTokenSets.remove(at: index)
            freeTokenSets.append(entry)
            return entry.tokens
        }
        let pieces = rejected.isEmpty ? vocabulary.pieceTokenIDs
            : vocabulary.pieceTokenIDs.filter { !rejected.contains($0) }
        let tokens = Self.merged(pieces, Self.merged(freeStops, [framing.endMessage]))
        if freeTokenSets.count == Self.maximumTokenSets { freeTokenSets.removeFirst() }
        freeTokenSets.append((rejected, tokens))
        return tokens
    }

    /// Every piece, the message tokens this grammar reads and the stops.
    private func released() -> [Int] {
        if let releasedMask { return releasedMask }
        let controls = Set([framing.messageModel, framing.contentThinking, contentText, framing.endMessage,
                            framing.invokeToolJSON] + freeStops)
        let mask = Self.merged(vocabulary.pieceTokenIDs, controls.sorted())
        releasedMask = mask
        return mask
    }

    /// The window after a text piece, or nil for a token that is no text
    /// piece or completes a message spelling.
    private func advancedWindow(_ window: [UInt8], _ tokenID: Int) -> [UInt8]? {
        guard vocabulary.pieces.indices.contains(tokenID), !vocabulary.stopTokenIDs.contains(tokenID),
              !vocabulary.pieces[tokenID].isEmpty else { return nil }
        return advance(window, vocabulary.pieces[tokenID])
    }

    /// The longest suffix of `window + piece` that still starts a message
    /// spelling, or nil when the piece completes one.
    private func advance(_ window: [UInt8], _ piece: [UInt8]) -> [UInt8]? {
        var window = window
        for byte in piece {
            window.append(byte)
            while !window.isEmpty && !markers.contains(where: { $0.starts(with: window) }) {
                window.removeFirst()
            }
            if markers.contains(where: { $0.count <= window.count && window.suffix($0.count).elementsEqual($0) }) {
                return nil
            }
        }
        return window
    }

    /// Two ascending lists of distinct ids as one.
    private static func merged(_ lhs: [Int], _ rhs: [Int]) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(lhs.count + rhs.count)
        var i = 0, j = 0
        while i < lhs.count || j < rhs.count {
            if j == rhs.count || (i < lhs.count && lhs[i] < rhs[j]) {
                result.append(lhs[i]); i += 1
            } else {
                result.append(rhs[j]); j += 1
            }
        }
        return result
    }
}
