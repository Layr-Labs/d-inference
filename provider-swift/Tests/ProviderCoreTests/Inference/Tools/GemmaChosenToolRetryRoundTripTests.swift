// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The chosen-tool retry's grammar at the byte level (`GemmaChosenToolRetry`,
/// `GemmaGrammarText`): every generated call that is valid by the schema as
/// sent is rendered in Gemma 4's call format, walked through the retry's
/// byte grammar (it must be ACCEPTED), parsed back with the release Gemma 4
/// parser, and its JSON arguments must EQUAL the instance.
@Suite("Gemma chosen-tool retry: every valid call round-trips through the byte grammar", .serialized)
struct GemmaChosenToolRetryRoundTripTests {
    static let tokenizer = TokenizerHandle(GemmaByteTokenizer(), toolConstraintContractVerified: true)
    static let budget = 8_192

    /// Free text the retry must be able to write (only where the schema
    /// takes it): line breaks, tabs, CR, '<' and a quote-marker look-alike,
    /// backslashes and quotes, non-ASCII.
    static let texts = [
        "line one\nline two", "tab\there", "cr\r\nlf", "<b>bold</b> <br/>", "if (a < b) { return a; }",
        "ends with <", "<|", "<|\"", "<|\"|", #"back\slash and "quotes""#, "café 😀",
    ]
    static let numbers: [MLXLMCommon.JSONValue] = [.int(0), .int(-3), .double(-2.5), .double(0.5), .double(12.75)]

    /// `value` written as the Gemma 4 call grammar spells it under `schema`
    /// (members in the compiled order), or nil when it cannot be.
    static func render(_ value: MLXLMCommon.JSONValue, _ schema: ToolValueSchema) -> String? {
        if case .null = value { return schema.nullable ? "null" : nil }
        switch (schema, value) {
        case (.object(let properties, _, _), .object(let members)):
            guard members.keys.allSatisfy({ key in properties.contains { $0.name == key } }) else { return nil }
            var parts: [String] = []
            for property in properties {
                guard let member = members[property.name] else { continue }
                guard let text = render(member, property.schema) else { return nil }
                parts.append(property.name + ":" + text)
            }
            return "{" + parts.joined(separator: ",") + "}"
        case (.array(let items, _, _, _), .array(let elements)):
            let texts = elements.map { render($0, items) }
            guard !texts.contains(where: { $0 == nil }) else { return nil }
            return "[" + texts.compactMap { $0 }.joined(separator: ",") + "]"
        case (.string, .string(let text)):
            return "<|\"|>" + text + "<|\"|>"
        case (.boolean, .bool(let flag)):
            return flag ? "true" : "false"
        case (.integer, .int(let number)), (.number, .int(let number)):
            return String(number)
        case (.integer, .double(let number)) where number == number.rounded() && abs(number) < 1e15:
            return String(Int(number))
        case (.number, .double(let number)):
            if let integer = Int(exactly: number) { return String(integer) }
            let text = String(number)
            return text.contains("e") ? nil : text
        default:
            return nil
        }
    }

    /// JSON equality with integers and doubles compared by value.
    static func same(_ a: MLXLMCommon.JSONValue, _ b: MLXLMCommon.JSONValue) -> Bool {
        switch (a, b) {
        case (.int(let x), .double(let y)), (.double(let y), .int(let x)): return Double(x) == y
        case (.object(let x), .object(let y)):
            return x.count == y.count && x.allSatisfy { key, value in y[key].map { same(value, $0) } ?? false }
        case (.array(let x), .array(let y)):
            return x.count == y.count && zip(x, y).allSatisfy { same($0, $1) }
        default:
            return a == b
        }
    }

    /// A JSONSerialization value as the parser's tool dictionary values.
    static func sendable(_ value: Any) -> any Sendable {
        switch value {
        case let object as [String: Any]: return object.mapValues(sendable) as [String: any Sendable]
        case let array as [Any]: return array.map(sendable) as [any Sendable]
        case let string as String: return string
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return number.boolValue
        case let number as NSNumber:
            return number.doubleValue == number.doubleValue.rounded() ? number.intValue : number.doubleValue
        default: return String(describing: value)
        }
    }

    /// The instances for `parameters`: the generator's bounds and branches,
    /// plus each top-level free-text and number field set to the extra texts
    /// and numbers, kept only where the schema as sent takes them.
    static func instances(_ parameters: [String: Any], oracle: ToolChoicePromptPolicy.Prepared, name: String,
                          generator: inout GemmaChosenToolRetryPropertyTests.Generator) -> [[String: MLXLMCommon.JSONValue]] {
        let generated = generator.instances(parameters).compactMap { value -> [String: MLXLMCommon.JSONValue]? in
            if case .object(let members) = value { return members }
            return nil
        }
        guard let base = generated.first else { return [] }
        var extra: [[String: MLXLMCommon.JSONValue]] = []
        let properties = parameters["properties"] as? [String: [String: Any]] ?? [:]
        for (key, property) in properties.sorted(by: { $0.key < $1.key }) {
            let type = property["type"] as? String
            let free = type == "string" && property["enum"] == nil && property["const"] == nil
                && property["pattern"] == nil && property["format"] == nil
            let candidates: [MLXLMCommon.JSONValue] = free ? texts.map { .string($0) }
                : (type == "number" || type == "integer") ? numbers : []
            for candidate in candidates {
                var variant = base
                variant[key] = candidate
                let call = ToolCall(function: .init(name: name, arguments: variant))
                if (try? ToolConstraintValidation.validate([call], prepared: oracle, responseStarted: false)) != nil {
                    extra.append(variant)
                }
            }
        }
        return generated + extra
    }

    @Test func everyValidCallRoundTripsThroughTheChosenToolByteGrammar() async throws {
        var generator = GemmaChosenToolRetryPropertyTests.Generator()
        var report: [String] = []
        try await GemmaGrammarText.$override.withValue(true) {
            for set in GemmaToolSetFixtures.sets {
                let raw = try #require(try JSONSerialization.jsonObject(with: Data(set.json.utf8)) as? [[String: Any]])
                let json = #"{"model":"gemma-4-26b-qat-4bit","stream":true,"tool_choice":"auto","max_tokens":8192,"messages":[{"role":"user","content":"x"}],"tools":"#
                    + set.json + "}"
                let request = try JSONDecoder().decode(OpenAIChatCompletionRequest.self, from: Data(json.utf8))
                var prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4")
                prepared.validatesAutoCallsBeforeStart = true
                var retried = 0, skipped = 0, walked = 0
                for (index, tool) in (request.tools ?? []).enumerated() {
                    let name = tool.function.name
                    guard let forced = InklingAutoCallRetry.forced(prepared, only: name),
                          let compiled = forced.compiledTools?.first else { skipped += 1; continue }
                    retried += 1
                    let constraint = try #require(try ToolConstraintFactory.make(
                        prepared: forced, request: request, tokenizer: Self.tokenizer,
                        modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
                        defaultMaxTokens: Self.budget, stopTokenIDs: [GemmaByteTokenizer.eos]))
                    let parameters = (raw[index]["function"] as? [String: Any])?["parameters"] as? [String: Any] ?? [:]
                    let oracle = try GemmaChosenToolRetryPropertyTests.oracle(for: raw[index])
                    let declaration = Self.sendable(raw[index]) as? [String: any Sendable] ?? [:]
                    for arguments in Self.instances(parameters, oracle: oracle, name: name, generator: &generator) {
                        guard let body = Self.render(.object(arguments), compiled.parameters) else {
                            Issue.record("\(set.name) \(name): a valid call the retry grammar cannot spell")
                            continue
                        }
                        let rendered = "<|tool_call>call:" + name + body + "<tool_call|>"
                        #expect(GemmaGrammarTextTests.accepts(constraint, GemmaByteTokenizer.tokens(rendered)),
                                "\(set.name) \(name): the byte grammar refuses a valid call")
                        // As the release stream reads it: the provider's router and
                        // the tool handler parse the frame into a call (the
                        // reasoning parser sees content events only); and the
                        // release one-shot parser, as the complete-call path does.
                        let routed = try await GemmaGrammarTextTests.throughRouter(
                            rendered, request: request, prepared: prepared)
                        #expect(routed.error == nil && routed.calls.count == 1 && routed.content.isEmpty,
                                "\(set.name) \(name): the router did not return one call")
                        #expect(routed.calls.first.map {
                            Self.same(.object($0.function.arguments), .object(arguments))
                        } == true, "\(set.name) \(name): the routed arguments differ from the call")
                        let parsed = GemmaFunctionParser().parse(content: rendered, tools: [declaration])
                        #expect(parsed.map { Self.same(.object($0.function.arguments), .object(arguments)) } == true,
                                "\(set.name) \(name): the parsed arguments differ from the call")
                        walked += 1
                    }
                }
                report.append("\(set.name): retry grammar for \(retried) of \(retried + skipped) tools; "
                    + "\(walked) valid calls accepted by the byte grammar and parsed back equal")
            }
        }
        #expect(generator.unknown.isEmpty, "\(generator.unknown.sorted())")
        print(report.joined(separator: "\n"))
    }
}
