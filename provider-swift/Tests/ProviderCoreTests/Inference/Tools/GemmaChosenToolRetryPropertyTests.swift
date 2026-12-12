// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The chosen-tool retry's grammar is never stricter than the caller's schema
/// (`GemmaChosenToolRetry`): for every tool of the synthetic sets whose schema
/// compiles as written or widens (`ForcedToolWiden`), every generated call that
/// is valid by the schema as sent (by this provider's port of the router's
/// rules) at each bound the widened grammar drops (lengths, item counts,
/// number bounds, `multipleOf`, patterns, formats, every union branch, `null`
/// in a type list, `const`, enums) is accepted by the compiled schema the
/// grammar is built from.
@Suite("Gemma chosen-tool retry: the widened grammar accepts every valid call")
struct GemmaChosenToolRetryPropertyTests {
    /// Valid instances of a JSON Schema, one variant per bound and branch.
    struct Generator {
        var unknown: Set<String> = []

        static let patterns: [String: [String]] = [
            "^[A-Z]{3}$": ["USD", "ZZZ"],
            #"^\+[0-9]{8,15}$"#: ["+12345678", "+123456789012345"],
            "^SKU-[0-9]{6}$": ["SKU-000000", "SKU-999999"],
            "^[0-9]{5}$": ["02134", "99999"],
        ]
        static let formats: [String: [String]] = [
            "date": ["2026-12-11", "2024-02-29"],
            "date-time": ["2026-12-11T15:00:00Z", "2026-12-11T15:00:00.125+05:30", "2026-12-11t15:00:00z",
                          "2026-12-11 15:00:00-08:00"],
            "time": ["15:00:00Z", "23:59:59+01:00"],
            "email": ["a@example.com", "first.last+tag@sub.example.org"],
            "uri": ["https://example.com/a?b=c#d", "urn:isbn:0451450523"],
            "uuid": ["123e4567-e89b-12d3-a456-426614174000"],
        ]

        static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

        static func json(_ value: Any) -> MLXLMCommon.JSONValue {
            switch value {
            case is NSNull: return .null
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return .bool(number.boolValue)
            case let number as NSNumber:
                let double = number.doubleValue
                return double == double.rounded() && abs(double) < 1e15 ? .int(Int(double)) : .double(double)
            case let string as String: return .string(string)
            case let array as [Any]: return .array(array.map(json))
            case let object as [String: Any]: return .object(object.mapValues(json))
            default: return .null
            }
        }

        mutating func instances(_ schema: [String: Any], depth: Int = 0) -> [MLXLMCommon.JSONValue] {
            guard depth < 8 else { return [] }
            if let constant = schema["const"] { return [Self.json(constant)] }
            if let values = schema["enum"] as? [Any] { return values.map(Self.json) }
            for key in ["anyOf", "oneOf"] {
                if let branches = schema[key] as? [[String: Any]] {
                    return branches.flatMap { instances($0, depth: depth + 1) }
                }
            }
            let types = (schema["type"] as? String).map { [$0] } ?? (schema["type"] as? [String]) ?? []
            var out: [MLXLMCommon.JSONValue] = []
            for type in types {
                switch type {
                case "null": out.append(.null)
                case "boolean": out += [.bool(true), .bool(false)]
                case "string": out += strings(schema).map { .string($0) }
                case "integer": out += integers(schema).map { .int($0) }
                case "number": out += numbers(schema).map { .double($0) }
                case "array": out += arrays(schema, depth: depth)
                case "object": out += objects(schema, depth: depth)
                default: unknown.insert("type \(type)")
                }
            }
            return out
        }

        mutating func strings(_ schema: [String: Any]) -> [String] {
            let minimum = Self.number(schema["minLength"]).map(Int.init) ?? 0
            let maximum = Self.number(schema["maxLength"]).map(Int.init)
            var candidates: [String]
            if let pattern = schema["pattern"] as? String {
                guard let matches = Self.patterns[pattern] else { unknown.insert("pattern \(pattern)"); return [] }
                candidates = matches
            } else if let format = schema["format"] as? String {
                guard let examples = Self.formats[format] else { unknown.insert("format \(format)"); return [] }
                candidates = examples
            } else {
                candidates = ["x", "", "line one\nline two", "02134", String(repeating: "a", count: minimum)]
                if let maximum { candidates.append(String(repeating: "b", count: maximum)) }
            }
            return candidates.filter { s in s.unicodeScalars.count >= minimum && maximum.map { m in s.unicodeScalars.count <= m } ?? true }
        }

        func integers(_ schema: [String: Any]) -> [Int] {
            var low = Self.number(schema["minimum"]).map { Int($0.rounded(.up)) }
            if let exclusive = Self.number(schema["exclusiveMinimum"]) { low = max(low ?? Int.min, Int(exclusive.rounded(.down)) + 1) }
            var high = Self.number(schema["maximum"]).map { Int($0.rounded(.down)) }
            if let exclusive = Self.number(schema["exclusiveMaximum"]) { high = min(high ?? Int.max, Int(exclusive.rounded(.up)) - 1) }
            let step = Self.number(schema["multipleOf"]).map(Int.init) ?? 1
            var candidates = [low, high, 0, 1, -3, 7].compactMap { $0 }
            if let low, step > 1 { candidates.append((low + step - 1) / step * step) }
            if let high, step > 1 { candidates.append(high / step * step) }
            return Array(Set(candidates.filter { v in
                (low.map { v >= $0 } ?? true) && (high.map { v <= $0 } ?? true) && v % step == 0
            })).sorted()
        }

        func numbers(_ schema: [String: Any]) -> [Double] {
            let minimum = Self.number(schema["minimum"]), maximum = Self.number(schema["maximum"])
            let exclusiveMinimum = Self.number(schema["exclusiveMinimum"]), exclusiveMaximum = Self.number(schema["exclusiveMaximum"])
            let step = Self.number(schema["multipleOf"])
            var candidates = [minimum, maximum, exclusiveMinimum.map { $0 + 0.25 }, exclusiveMaximum.map { $0 - 0.25 },
                              0, 1.5, 19.99].compactMap { $0 }
            if let step, let minimum { candidates.append((minimum / step).rounded(.up) * step) }
            if let step, let maximum { candidates.append((maximum / step).rounded(.down) * step) }
            return Array(Set(candidates.filter { v in
                (minimum.map { v >= $0 } ?? true) && (maximum.map { v <= $0 } ?? true)
                    && (exclusiveMinimum.map { v > $0 } ?? true) && (exclusiveMaximum.map { v < $0 } ?? true)
                    && (step.map { s in abs(v / s - (v / s).rounded()) < 1e-9 } ?? true)
            })).sorted()
        }

        mutating func arrays(_ schema: [String: Any], depth: Int) -> [MLXLMCommon.JSONValue] {
            let items = instances(schema["items"] as? [String: Any] ?? [:], depth: depth + 1)
            let minimum = Self.number(schema["minItems"]).map(Int.init) ?? 0
            let maximum = Self.number(schema["maxItems"]).map(Int.init) ?? max(minimum, 1) + 1
            guard minimum <= maximum, minimum == 0 || !items.isEmpty else { return [] }
            let unique = schema["uniqueItems"] as? Bool == true
            return Array(Set([minimum, maximum, min(minimum + 1, maximum)])).sorted().compactMap { count in
                if unique {
                    guard items.count >= count else { return nil }
                    return .array(Array(items.prefix(count)))
                }
                return .array((0 ..< count).map { items[$0 % max(items.count, 1)] })
            }
        }

        mutating func objects(_ schema: [String: Any], depth: Int) -> [MLXLMCommon.JSONValue] {
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            let required = schema["required"] as? [String] ?? []
            var base: [String: MLXLMCommon.JSONValue] = [:]
            for name in required {
                guard let first = instances(properties[name] ?? [:], depth: depth + 1).first else { return [] }
                base[name] = first
            }
            var out: [MLXLMCommon.JSONValue] = [.object(base)]
            for name in properties.keys.sorted() {
                for value in instances(properties[name] ?? [:], depth: depth + 1) {
                    var variant = base
                    variant[name] = value
                    out.append(.object(variant))
                }
            }
            return out
        }
    }

    /// A Gemma 4 `auto` request declaring `tool` alone, whose checks assert
    /// formats and patterns: the oracle for "valid by the schema as sent".
    static func oracle(for tool: [String: Any]) throws -> ToolChoicePromptPolicy.Prepared {
        let toolJSON = String(decoding: try JSONSerialization.data(withJSONObject: tool), as: UTF8.self)
        let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"tool_choice":"auto","messages":[{"role":"user","content":"x"}],"tools":["#
            + toolJSON + "]}"
        let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
        var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
        prepared.validatesAutoCallsBeforeStart = true
        return prepared
    }

    @Test func everyValidCallAtADroppedBoundIsAcceptedByTheChosenToolGrammar() throws {
        var generator = Generator()
        var report: [String] = []
        for set in GemmaToolSetFixtures.sets {
            let raw = try #require(try JSONSerialization.jsonObject(with: Data(set.json.utf8)) as? [[String: Any]])
            let tools = try JSONDecoder().decode([OpenAITool].self, from: Data(set.json.utf8))
            #expect(raw.count == tools.count)
            var asWritten = 0, widened = 0, neither = 0, accepted = 0
            for (index, tool) in tools.enumerated() {
                let parameters = (raw[index]["function"] as? [String: Any])?["parameters"] as? [String: Any] ?? [:]
                let compiled: CompiledToolSchema
                if let plain = (try? ToolConstraintSchemaCompiler.compile(tools: [tool], mode: .required))?.first {
                    asWritten += 1
                    compiled = plain
                } else if let loosened = ForcedToolWiden.widenedTools([tool], mode: .required)?.first {
                    widened += 1
                    compiled = loosened
                } else {
                    neither += 1
                    continue
                }
                let oracle = try Self.oracle(for: raw[index])
                let instances = generator.instances(parameters)
                #expect(!instances.isEmpty, "\(set.name) \(tool.function.name): no instance generated")
                for instance in instances {
                    guard case .object(let arguments) = instance else { continue }
                    let call = ToolCall(function: .init(name: tool.function.name, arguments: arguments))
                    #expect((try? ToolConstraintValidation.validate([call], prepared: oracle, responseStarted: false)) != nil,
                            "\(set.name) \(tool.function.name): a generated instance is not valid as sent")
                    #expect(ToolConstraintValidation.satisfies(instance, schema: compiled.parameters),
                            "\(set.name) \(tool.function.name): the chosen-tool grammar refuses a valid call")
                    accepted += 1
                }
            }
            report.append("\(set.name): \(tools.count) tools; \(asWritten) compile as written, \(widened) widen, "
                + "\(neither) neither; a refused call is retryable for \(asWritten + widened) of \(tools.count) "
                + "tools; \(accepted) valid instances accepted")
        }
        #expect(generator.unknown.isEmpty, "keywords the generator cannot cover: \(generator.unknown.sorted())")
        print(report.joined(separator: "\n"))
    }

    /// Bounds the synthetic sets do not carry: exclusive number bounds, a
    /// `multipleOf` on a number, item counts with unique items, a URI and a
    /// UUID, a nullable union.
    @Test func boundsBeyondTheSetsAreAcceptedToo() throws {
        let tool: [String: Any] = ["type": "function", "function": [
            "name": "measure",
            "parameters": [
                "type": "object",
                "properties": [
                    "ratio": ["type": "number", "exclusiveMinimum": 0, "exclusiveMaximum": 1],
                    "price": ["type": "number", "minimum": 0, "multipleOf": 0.25],
                    "tags": ["type": "array", "items": ["type": "string", "enum": ["a", "b", "c"]],
                             "minItems": 1, "maxItems": 3, "uniqueItems": true],
                    "link": ["type": "string", "format": "uri"],
                    "id": ["type": "string", "format": "uuid"],
                    "note": ["type": ["string", "null"], "maxLength": 4],
                ] as [String: Any],
                "required": ["ratio", "price", "tags", "link", "id"],
                "additionalProperties": false,
            ] as [String: Any],
        ] as [String: Any]]
        let data = try JSONSerialization.data(withJSONObject: tool)
        let decoded = try JSONDecoder().decode(OpenAITool.self, from: data)
        let compiled = (try? ToolConstraintSchemaCompiler.compile(tools: [decoded], mode: .required))?.first
            ?? ForcedToolWiden.widenedTools([decoded], mode: .required)?.first
        guard let compiled else {
            // The retry would not act on it (today's path): nothing to accept.
            print("measure neither compiles nor widens: the chosen-tool retry keeps today's path")
            return
        }
        var generator = Generator()
        let parameters = (tool["function"] as? [String: Any])?["parameters"] as? [String: Any] ?? [:]
        let oracle = try Self.oracle(for: tool)
        let instances = generator.instances(parameters)
        #expect(instances.count > 5)
        for instance in instances {
            guard case .object(let arguments) = instance else { continue }
            let call = ToolCall(function: .init(name: "measure", arguments: arguments))
            #expect((try? ToolConstraintValidation.validate([call], prepared: oracle, responseStarted: false)) != nil)
            #expect(ToolConstraintValidation.satisfies(instance, schema: compiled.parameters))
        }
        #expect(generator.unknown.isEmpty)
    }
}
