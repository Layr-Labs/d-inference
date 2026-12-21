// Copyright © 2026 Eigen Labs.
//
// Deterministic generators and request/grammar helpers for the T5-FUZZ
// adversarial tool-call suite. Fixed SplitMix64 seeds only; no randomness
// from the system clock, process seed or environment.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

enum AdversarialFuzzSeeds {
    static let seeds: [UInt64] = [
        0x5EED_0001, 0x5EED_0002, 0x5EED_0003, 0x5EED_0004,
    ]
}

struct FuzzSplitMix64: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

struct FuzzRNG {
    private var generator: FuzzSplitMix64

    init(seed: UInt64) {
        generator = FuzzSplitMix64(seed: seed)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        Int.random(in: range, using: &generator)
    }

    mutating func chance(_ probability: Double) -> Bool {
        Double.random(in: 0..<1, using: &generator) < probability
    }

    mutating func pick<T>(_ values: [T]) -> T {
        values[int(0...(values.count - 1))]
    }
}

// MARK: - JSON text writer

enum FuzzJSONWriter {
    static func escape(_ string: String) -> String {
        var output = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"":
                output += "\\\""
            case "\\":
                output += "\\\\"
            case "\n":
                output += "\\n"
            case "\r":
                output += "\\r"
            case "\t":
                output += "\\t"
            default:
                if scalar.value < 0x20 {
                    output += String(format: "\\u%04x", scalar.value)
                } else {
                    output.unicodeScalars.append(scalar)
                }
            }
        }
        return output + "\""
    }

    static func text(_ value: MLXLMCommon.JSONValue) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let integer):
            return String(integer)
        case .double(let number):
            return String(number)
        case .string(let string):
            return escape(string)
        case .array(let items):
            return "[" + items.map(text).joined(separator: ",") + "]"
        case .object(let object):
            let keys = object.keys.sorted()
            return "{" + keys.map { escape($0) + ":" + text(object[$0]!) }.joined(separator: ",") + "}"
        }
    }
}

// MARK: - Schema and value model

struct FuzzMember {
    let name: String
    let shape: FuzzShape
    let required: Bool
}

indirect enum FuzzShape {
    case object([FuzzMember], additional: Bool, nullable: Bool)
    case array(FuzzShape, minItems: Int, maxItems: Int?, nullable: Bool)
    case string(values: [String]?, nullable: Bool)
    case integer(values: [Int]?, nullable: Bool)
    case number(nullable: Bool)
    case boolean(values: [Bool]?, nullable: Bool)
    case null

    var jsonSchema: MLXLMCommon.JSONValue {
        switch self {
        case .object(let members, let additional, let nullable):
            var object: [String: MLXLMCommon.JSONValue] = [
                "type": nullable
                    ? .array([.string("object"), .string("null")])
                    : .string("object"),
                "properties": .object(Dictionary(
                    members.map { ($0.name, $0.shape.jsonSchema) },
                    uniquingKeysWith: { first, _ in first })),
                "additionalProperties": .bool(additional),
            ]
            let required = members.filter(\.required).map { MLXLMCommon.JSONValue.string($0.name) }
            if !required.isEmpty {
                object["required"] = .array(required)
            }
            return .object(object)

        case .array(let items, let minItems, let maxItems, let nullable):
            var object: [String: MLXLMCommon.JSONValue] = [
                "type": nullable
                    ? .array([.string("array"), .string("null")])
                    : .string("array"),
                "items": items.jsonSchema,
            ]
            if minItems > 0 { object["minItems"] = .int(minItems) }
            if let maxItems { object["maxItems"] = .int(maxItems) }
            return .object(object)

        case .string(let values, let nullable):
            var typeValue: MLXLMCommon.JSONValue = .string("string")
            if nullable {
                typeValue = .array([.string("string"), .string("null")])
            }
            var object: [String: MLXLMCommon.JSONValue] = ["type": typeValue]
            if let values {
                var members = values.map { MLXLMCommon.JSONValue.string($0) }
                if nullable { members.append(.null) }
                object["enum"] = .array(members)
            }
            return .object(object)

        case .integer(let values, let nullable):
            var typeValue: MLXLMCommon.JSONValue = .string("integer")
            if nullable {
                typeValue = .array([.string("integer"), .string("null")])
            }
            var object: [String: MLXLMCommon.JSONValue] = ["type": typeValue]
            if let values {
                var members = values.map { MLXLMCommon.JSONValue.int($0) }
                if nullable { members.append(.null) }
                object["enum"] = .array(members)
            }
            return .object(object)

        case .number(let nullable):
            return .object([
                "type": nullable
                    ? .array([.string("number"), .string("null")])
                    : .string("number"),
            ])

        case .boolean(let values, let nullable):
            var typeValue: MLXLMCommon.JSONValue = .string("boolean")
            if nullable {
                typeValue = .array([.string("boolean"), .string("null")])
            }
            var object: [String: MLXLMCommon.JSONValue] = ["type": typeValue]
            if let values {
                var members = values.map { MLXLMCommon.JSONValue.bool($0) }
                if nullable { members.append(.null) }
                object["enum"] = .array(members)
            }
            return .object(object)

        case .null:
            return .object(["type": .string("null")])
        }
    }

    var schemaJSONText: String {
        FuzzJSONWriter.text(jsonSchema)
    }
}

indirect enum FuzzValue {
    case null
    case bool(Bool)
    case int(Int)
    case number(String)
    case string(String)
    case array([FuzzValue])
    case object([(String, FuzzValue)])

    var jsonValue: MLXLMCommon.JSONValue {
        switch self {
        case .null:
            return .null
        case .bool(let flag):
            return .bool(flag)
        case .int(let integer):
            return .int(integer)
        case .number(let spelling):
            if spelling.contains(".") || spelling.contains("e") || spelling.contains("E") {
                return .double(Double(spelling) ?? 0)
            }
            return .int(Int(spelling) ?? 0)
        case .string(let string):
            return .string(string)
        case .array(let items):
            return .array(items.map(\.jsonValue))
        case .object(let pairs):
            return .object(Dictionary(
                pairs.map { ($0.0, $0.1.jsonValue) },
                uniquingKeysWith: { first, _ in first }))
        }
    }

    var jsonText: String {
        FuzzJSONWriter.text(jsonValue)
    }

    /// Gemma 4 call grammar syntax: strings are `<|"|>…<|"|>`, objects and
    /// arrays are JSON-shaped with sorted keys, numbers are as spelled.
    func gemmaText() -> String {
        switch self {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let integer):
            return String(integer)
        case .number(let spelling):
            return spelling
        case .string(let string):
            return "<|\"|>\(string)<|\"|>"
        case .array(let items):
            return "[" + items.map { $0.gemmaText() }.joined(separator: ",") + "]"
        case .object(let pairs):
            return "{" + pairs.sorted { $0.0 < $1.0 }
                .map { "\($0.0):\($0.1.gemmaText())" }
                .joined(separator: ",") + "}"
        }
    }

    /// Qwen 3.5/Qwen 4 XML parameter text. Strings are raw text; structured
    /// values are compact JSON with sorted keys.
    func qwenParameterText() -> String {
        switch self {
        case .null:
            return "null"
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let integer):
            return String(integer)
        case .number(let spelling):
            return spelling
        case .string(let string):
            return string
        case .array, .object:
            return jsonText
        }
    }
}

// MARK: - Schema and value generator

struct FuzzSchemaGenerator {
    private(set) var rng: FuzzRNG

    /// Strings that fit every grammar under test: no `<`, no control bytes,
    /// valid UTF-8 (including combining marks and 4-byte scalars), quotes and a
    /// backslash.
    static let safeStrings: [String] = [
        "plain", "caf\u{E9}", "c\u{327}", "\u{65E5}\u{672C}\u{8A9E}",
        "\u{1F600}", "quote\"inside", "back\\slash", "slash/path",
        "two words", "A-1", "celsius", "fahrenheit",
    ]

    static let propertyNames: [String] = [
        "a", "b", "id", "name", "count", "x-y", "k_9", "Key", "note",
        "list", "ratio", "flag", "kind", "text",
    ]

    static let numberSpellings: [String] = [
        "0", "-0", "2.5", "-0.25", "0.125", "12.75",
    ]

    static let integerEnumPool: [Int] = [-5, -1, 0, 1, 7, 42, 999]

    var allowsNullable = false
    var allowsNullShape = false

    init(seed: UInt64) {
        rng = FuzzRNG(seed: seed)
    }

    mutating func parameters() -> FuzzShape {
        let count = rng.int(1...3)
        var used = Set<String>()
        var members: [FuzzMember] = []
        for index in 0..<count {
            var attempts = 0
            var name = ""
            while attempts < 32 {
                attempts += 1
                let candidate = rng.pick(Self.propertyNames)
                if used.insert(candidate).inserted {
                    name = candidate
                    break
                }
            }
            if name.isEmpty { continue }
            let required = index == 0 || rng.chance(0.6)
            members.append(FuzzMember(name: name, shape: shape(depth: 1), required: required))
        }
        if members.isEmpty {
            members.append(FuzzMember(name: "a", shape: .string(values: nil, nullable: false), required: true))
        }
        return .object(members, additional: rng.chance(0.35), nullable: false)
    }

    mutating func shape(depth: Int) -> FuzzShape {
        let nullable = allowsNullable && depth > 0 && rng.chance(0.18)
        let kind = rng.int(0...7)
        switch kind {
        case 0, 1:
            if rng.chance(0.35) {
                let count = rng.int(1...3)
                var values = Set<String>()
                while values.count < count {
                    values.insert(rng.pick(Self.safeStrings))
                }
                return .string(values: values.sorted(), nullable: nullable)
            }
            return .string(values: nil, nullable: nullable)

        case 2:
            if rng.chance(0.35) {
                let count = rng.int(1...3)
                var values = Set<Int>()
                while values.count < count {
                    values.insert(rng.pick(Self.integerEnumPool))
                }
                return .integer(values: values.sorted(), nullable: nullable)
            }
            return .integer(values: nil, nullable: nullable)

        case 3:
            return .number(nullable: nullable)

        case 4:
            if rng.chance(0.35) {
                let values: [Bool]
                switch rng.int(0...2) {
                case 0: values = [true]
                case 1: values = [false]
                default: values = [true, false]
                }
                return .boolean(values: values, nullable: nullable)
            }
            return .boolean(values: nil, nullable: nullable)

        case 5:
            if allowsNullShape { return .null }
            return .string(values: nil, nullable: nullable)

        case 6:
            if depth < 3 {
                let minItems = rng.int(0...2)
                let maxItems: Int? = rng.chance(0.5)
                    ? minItems + rng.int(0...2)
                    : nil
                return .array(shape(depth: depth + 1), minItems: minItems, maxItems: maxItems, nullable: nullable)
            }
            return .boolean(values: nil, nullable: nullable)

        default:
            if depth < 3 {
                let count = rng.int(1...3)
                var used = Set<String>()
                var members: [FuzzMember] = []
                for index in 0..<count {
                    let name = rng.pick(Self.propertyNames)
                    if !used.insert(name).inserted { continue }
                    members.append(FuzzMember(
                        name: name,
                        shape: shape(depth: depth + 1),
                        required: index == 0 || rng.chance(0.6)))
                }
                if members.isEmpty {
                    members.append(FuzzMember(
                        name: "a", shape: .string(values: nil, nullable: false), required: true))
                }
                return .object(members, additional: rng.chance(0.35), nullable: nullable)
            }
            return .number(nullable: nullable)
        }
    }

    mutating func value(_ shape: FuzzShape) -> FuzzValue {
        switch shape {
        case .object(let members, _, let nullable):
            if nullable && rng.chance(0.2) { return .null }
            var pairs: [(String, FuzzValue)] = []
            for member in members.sorted(by: { $0.name < $1.name }) {
                if member.required || rng.chance(0.55) {
                    pairs.append((member.name, value(member.shape)))
                }
            }
            return .object(pairs)

        case .array(let items, let minItems, let maxItems, let nullable):
            if nullable && rng.chance(0.2) { return .null }
            let cap = maxItems ?? minItems + 2
            let upper = max(minItems, min(cap, minItems + 3))
            let count = rng.int(minItems...upper)
            return .array((0..<count).map { _ in value(items) })

        case .string(let values, let nullable):
            if nullable && rng.chance(0.2) { return .null }
            if let values, !values.isEmpty { return .string(rng.pick(values)) }
            return .string(rng.pick(Self.safeStrings))

        case .integer(let values, let nullable):
            if nullable && rng.chance(0.2) { return .null }
            if let values, !values.isEmpty { return .int(rng.pick(values)) }
            return .int(rng.int(-99...99))

        case .number(let nullable):
            if nullable && rng.chance(0.2) { return .null }
            return .number(rng.pick(Self.numberSpellings))

        case .boolean(let values, let nullable):
            if nullable && rng.chance(0.2) { return .null }
            if let values, !values.isEmpty { return .bool(rng.pick(values)) }
            return .bool(rng.chance(0.5))

        case .null:
            return .null
        }
    }

    /// A value the shape's schema must refuse, or nil when this generator
    /// cannot express one for the shape (a free non-enum string accepts every
    /// text).
    mutating func invalidValue(_ shape: FuzzShape) -> FuzzValue? {
        switch shape {
        case .object(let members, let additional, let nullable):
            if let required = members.first(where: \.required) {
                let pairs = members.sorted { $0.name < $1.name }
                    .filter { $0.name != required.name && ($0.required || rng.chance(0.5)) }
                    .map { ($0.name, value($0.shape)) }
                return .object(pairs)
            }
            if !additional {
                var pairs = members.sorted { $0.name < $1.name }
                    .map { ($0.name, value($0.shape)) }
                pairs.append(("fuzz_extra_key", .string("extra")))
                return .object(pairs)
            }
            if let member = members.first {
                if let bad = invalidValue(member.shape) {
                    var pairs = members.sorted { $0.name < $1.name }
                        .filter { $0.name != member.name && $0.required }
                        .map { ($0.name, value($0.shape)) }
                    pairs.append((member.name, bad))
                    return .object(pairs)
                }
            }
            if !nullable { return .array([.string("not-an-object")]) }
            return nil

        case .array(let items, let minItems, let maxItems, _):
            if minItems > 0 { return .array([]) }
            if let maxItems {
                return .array((0...maxItems).map { _ in value(items) })
            }
            return .string("not-an-array")

        case .string(let values, _):
            guard values != nil else { return nil }
            return .string("__fuzz_invalid_enum__")

        case .integer(let values, _):
            if let values {
                var candidate = 12_345
                while values.contains(candidate) { candidate += 1 }
                return .int(candidate)
            }
            return .string("not-an-integer")

        case .number:
            return .string("not-a-number")

        case .boolean(let values, _):
            if let values, values.count == 1 {
                return .bool(!values[0])
            }
            return .string("not-a-boolean")

        case .null:
            return .string("not-null")
        }
    }
}

// MARK: - Frames, requests, and grammar helpers

enum FuzzHarnessError: Error {
    case noConstraint
    case noHandler
}

enum FuzzSupport {
    static func tool(name: String, schema: FuzzShape) -> OpenAITool {
        OpenAITool(function: .init(name: name, description: "fuzz", parameters: schema.jsonSchema))
    }

    static func tool(name: String, parameters: MLXLMCommon.JSONValue) -> OpenAITool {
        OpenAITool(function: .init(name: name, description: "fuzz", parameters: parameters))
    }

    static func toolsJSON(name: String, schema: FuzzShape) -> String {
        "[{\"type\":\"function\",\"function\":{\"name\":\(FuzzJSONWriter.escape(name)),"
            + "\"description\":\"fuzz\",\"parameters\":\(schema.schemaJSONText)}}]"
    }

    static func toolsJSON(name: String, parametersJSON: String) -> String {
        "[{\"type\":\"function\",\"function\":{\"name\":\(FuzzJSONWriter.escape(name)),"
            + "\"description\":\"fuzz\",\"parameters\":\(parametersJSON)}}]"
    }

    static func gemmaFrame(name: String, value: FuzzValue) -> String {
        let arguments: String
        if case .object(let pairs) = value {
            arguments = pairs.sorted { $0.0 < $1.0 }
                .map { "\($0.0):\($0.1.gemmaText())" }
                .joined(separator: ",")
        } else {
            arguments = value.gemmaText()
        }
        return "<|tool_call>call:\(name){\(arguments)}<tool_call|>"
    }

    static func qwenFrame(name: String, value: FuzzValue) -> String {
        let parameters: String
        if case .object(let pairs) = value {
            parameters = pairs.sorted { $0.0 < $1.0 }
                .map { "<parameter=\($0.0)>\n\($0.1.qwenParameterText())\n</parameter>\n" }
                .joined()
        } else {
            parameters = ""
        }
        return "<tool_call>\n<function=\(name)>\n\(parameters)</function>\n</tool_call>"
    }

    static func strictTools(_ tools: [OpenAITool]) -> [OpenAITool] {
        tools.map { tool in
            var copy = tool
            copy.function.strict = true
            return copy
        }
    }

    static func nonStreamingRequest(
        tools: [OpenAITool],
        choice: OpenAIToolChoice,
        parallel: Bool = false,
        model: String = "gemma-4-fuzz",
        maxTokens: Int = 512
    ) -> OpenAIChatCompletionRequest {
        OpenAIChatCompletionRequest(
            model: model,
            messages: [.init(role: .user, content: .text("Call it."))],
            tools: tools,
            toolChoice: choice,
            parallelToolCalls: parallel,
            maxTokens: maxTokens)
    }

    static func streamingRequest(
        tools: [OpenAITool],
        choice: OpenAIToolChoice? = nil,
        parallel: Bool = true,
        strict: Bool = false,
        model: String = "gemma-4-fuzz",
        maxTokens: Int = 512,
        streamToolCalls: Bool = true
    ) -> OpenAIChatCompletionRequest {
        var request = OpenAIChatCompletionRequest(
            model: model,
            messages: [.init(role: .user, content: .text("Call it."))],
            tools: strict ? strictTools(tools) : tools,
            toolChoice: choice,
            parallelToolCalls: parallel,
            stream: true,
            streamOptions: .init(includeUsage: true))
        request.streamToolCallDeltas = streamToolCalls
        request.maxTokens = maxTokens
        return request
    }

    // MARK: Gemma token grammar

    static let gemmaHandle = TokenizerHandle(
        GemmaByteTokenizer(), toolConstraintContractVerified: true)

    static func gemmaRequest(
        tools: [OpenAITool],
        choice: OpenAIToolChoice = .mode(.required),
        parallel: Bool = false,
        maxTokens: Int = 8_192
    ) -> OpenAIChatCompletionRequest {
        nonStreamingRequest(
            tools: tools, choice: choice, parallel: parallel,
            model: "gemma-4-fuzz", maxTokens: maxTokens)
    }

    static func gemmaConstraint(
        tools: [OpenAITool],
        choice: OpenAIToolChoice = .mode(.required),
        parallel: Bool = false,
        maxTokens: Int = 8_192
    ) throws -> any CBv2TokenConstraint {
        let request = gemmaRequest(
            tools: tools, choice: choice, parallel: parallel, maxTokens: maxTokens)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4_text")
        guard let constraint = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: gemmaHandle,
            modelContext: ChatTemplateFixContext(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: maxTokens,
            stopTokenIDs: [GemmaByteTokenizer.eos]
        ) else {
            throw FuzzHarnessError.noConstraint
        }
        return constraint
    }

    static func gemmaWalk(
        _ text: String,
        constraint: any CBv2TokenConstraint,
        maxTokens: Int = 8_192
    ) -> Int? {
        var state = constraint.initialState
        let tokens = GemmaByteTokenizer.tokens(text)
        for (offset, token) in tokens.enumerated() {
            guard offset < maxTokens,
                  constraint.allowedTokenIDs(state: state, remainingTokens: maxTokens - offset).contains(token),
                  let next = constraint.nextState(state: state, tokenID: token)
            else { return nil }
            state = next
        }
        return state
    }

    static func gemmaAccepts(
        _ text: String,
        constraint: any CBv2TokenConstraint,
        maxTokens: Int = 8_192
    ) -> Bool {
        guard let state = gemmaWalk(text, constraint: constraint, maxTokens: maxTokens) else {
            return false
        }
        let remaining = maxTokens - GemmaByteTokenizer.tokens(text).count
        guard remaining > 0 else { return false }
        return constraint.allowedTokenIDs(state: state, remainingTokens: remaining)
            .contains(GemmaByteTokenizer.eos)
    }

    // MARK: Qwen 4 token grammar (argument grammar)

    static func qwen4Constraint(
        toolsJSON: String,
        parallel: Bool = true,
        maxTokens: Int = 512
    ) throws -> QwenStrictToolConstraint {
        let body = StrictToolFixture.body(
            tools: toolsJSON, parallel: parallel, maxTokens: maxTokens)
        let (request, prepared) = try StrictToolFixture.prepared(body, modelType: "qwen4_moe")
        guard let constraint = QwenStrictToolGrammar.constraint(
            prepared: prepared,
            request: request,
            parser: .qwen35,
            tokenizer: StrictToolFixture.handle,
            modelType: "qwen4_moe",
            defaultMaxTokens: maxTokens,
            stopTokenIDs: StrictToolFixture.stops,
            promptTokens: QwenByteTestTokenizer.tokens(
                QwenByteTestTokenizer.prompt(thinking: false)),
            runsTokenConstraints: true,
            setting: .off,
            argumentGrammar: .models(ToolArgumentGrammar.qwen4ModelTypes)
        ) else {
            throw FuzzHarnessError.noConstraint
        }
        return constraint
    }

    static func qwen4Walk(_ text: String, constraint: QwenStrictToolConstraint) -> Int? {
        StrictToolFixture.walk(text, constraint)
    }

    // MARK: Streaming router and handler

    static func gemmaStreamingRouter(
        request: OpenAIChatCompletionRequest,
        prepared: ToolChoicePromptPolicy.Prepared
    ) throws -> NativeToolStreamRouter {
        guard let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: "gemma4",
            streamToolCalls: true
        ) else {
            throw FuzzHarnessError.noHandler
        }
        return NativeToolStreamRouter(
            handler: handler,
            requiresToolCall: prepared.requiresToolCall,
            nativePrefix: nil,
            streamedCalls: prepared)
    }

    static func runStream(
        _ text: String,
        router: inout NativeToolStreamRouter,
        chunking: Int,
        finishText: Bool = true,
        finishToolCalls: Bool = true,
        truncated: Bool = false,
        cutAtLimit: Bool = false
    ) throws -> [MLXServerGenerationEvent] {
        let characters = Array(text)
        var events: [MLXServerGenerationEvent] = []
        for start in stride(from: 0, to: characters.count, by: max(chunking, 1)) {
            let end = min(start + max(chunking, 1), characters.count)
            events += try router.process(String(characters[start..<end]))
        }
        if finishText { events += try router.finishText(cutAtLimit: cutAtLimit) }
        if finishToolCalls {
            events += try router.finishToolCalls(truncated: truncated, cutAtLimit: cutAtLimit)
        }
        return events
    }

    static func deltas(_ events: [MLXServerGenerationEvent]) -> [ServerToolCallDelta] {
        events.compactMap { event in
            if case .toolCallDelta(let delta) = event { return delta }
            return nil
        }
    }

    static func qwenCompleteCalls(
        _ content: String,
        request: OpenAIChatCompletionRequest,
        prepared: ToolChoicePromptPolicy.Prepared,
        modelType: String = "qwen4_moe"
    ) throws -> [ToolCall] {
        guard let handler = try ToolStreamPreparation.makeHandler(
            request: request, prepared: prepared, modelType: modelType,
            streamToolCalls: false
        ) else {
            throw FuzzHarnessError.noHandler
        }
        _ = handler.processChunk(content)
        return handler.finish()
    }
}
