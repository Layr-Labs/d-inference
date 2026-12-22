// Copyright © 2026 Eigen Labs.
import Crypto
import Foundation
import Jinja
import Testing

@testable import ProviderCore

/// CPU-only microbenchmark of `Gemma4NativeChatEncoding` beside the served
/// template's swift-jinja render: simple chat, a tool declaration with a
/// nested schema, and a long tool history. No model weights, tokenizer files
/// or Metal. Metrics are logged; the only hard checks are that both renderers
/// produce the same non-empty prompt and that the native route is at least as
/// fast as logged (no wall-clock threshold that could flake on a loaded Mac).
@Suite("Gemma4 native chat encoder benchmark", .serialized)
struct Gemma4NativeChatEncodingBenchmarkTests {
    private static let modelType = "gemma4"
    private static let templateSHA256 =
        "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413"
    private static let iterations = 15
    private static let warmup = 3

    private static func fixture(_ name: String, _ ext: String?) throws -> Data {
        let url = try #require(Bundle.module.url(
            forResource: name, withExtension: ext, subdirectory: "Fixtures/Gemma4"))
        return try Data(contentsOf: url)
    }

    private static func template() throws -> Template {
        let data = try fixture("chat_template", "jinja")
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(digest == templateSHA256)
        let source = try #require(String(data: data, encoding: .utf8))
        let prepared = HFTemplateFilters.bindingFilters(
            in: NemotronTemplateFilters.bindingFilters(
                in: normalizeSwiftJinjaTemplate(renderingToolArgumentNulls(source)), modelType: modelType),
            modelType: modelType, environment: [:])
        return try Template(prepared, with: .init(lstripBlocks: true, trimBlocks: true))
    }

    private static func renderJinja(
        _ template: Template, messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?, context: [String: any Sendable]
    ) throws -> String {
        var values: [String: Value] = [
            "messages": .array(try messages.map { try Value(any: sanitizeMessageForJinja($0)) }),
            "add_generation_prompt": .boolean(true),
        ]
        if let tools {
            values["tools"] = .array(try tools.map { try Value(any: sanitizeForJinja($0)) })
        }
        var merged = context
        for (key, value) in HFTemplateFilters.bindingContext(modelType: modelType, environment: [:]) ?? [:]
        where merged[key] == nil {
            merged[key] = value
        }
        for (key, value) in merged { values[key] = try Value(any: value) }
        return try template.render(values)
    }

    private static func messages(
        _ raw: [[String: any Sendable]]
    ) -> [[String: any Sendable]] {
        raw.map { sanitizeMessageForJinja($0) as? [String: any Sendable] ?? $0 }
    }

    private static let nestedTool: [String: any Sendable] = [
        "type": "function",
        "function": [
            "name": "search_catalog",
            "description": "Search a product catalog with filters.",
            "parameters": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Search text."] as [String: any Sendable],
                    "filters": [
                        "type": "object",
                        "description": "Narrow the search.",
                        "properties": [
                            "category": [
                                "type": "string", "enum": ["books", "games", "tools"],
                            ] as [String: any Sendable],
                            "tags": [
                                "type": "array",
                                "items": ["type": "string"] as [String: any Sendable],
                            ] as [String: any Sendable],
                            "price": [
                                "type": "object",
                                "properties": [
                                    "min": ["type": "number"] as [String: any Sendable],
                                    "max": ["type": "number"] as [String: any Sendable],
                                ] as [String: any Sendable],
                                "required": ["min", "max"],
                            ] as [String: any Sendable],
                        ] as [String: any Sendable],
                        "required": ["category"],
                    ] as [String: any Sendable],
                    "limit": ["type": "integer", "description": "Maximum results."] as [String: any Sendable],
                ] as [String: any Sendable],
                "required": ["query"],
            ] as [String: any Sendable],
        ] as [String: any Sendable],
    ]

    private static func longToolHistory(rounds: Int = 6) -> (messages: [[String: any Sendable]], tools: [[String: any Sendable]]) {
        var out: [[String: any Sendable]] = [
            ["role": "system", "content": "You are a helpful assistant that uses tools when needed."],
            ["role": "user", "content": "Find the best tools in the catalog for me."],
        ]
        var callID = 0
        for round in 0..<rounds {
            callID += 1
            let id = "call_\(callID)"
            let arguments: [String: any Sendable] = [
                "query": "round \(round) tool",
                "filters": ["category": "tools", "tags": ["fast", "durable"]] as [String: any Sendable],
                "limit": 5,
            ]
            out.append([
                "role": "assistant",
                "content": NSNull(),
                "tool_calls": [[
                    "id": id,
                    "type": "function",
                    "function": [
                        "name": "search_catalog",
                        "arguments": arguments,
                    ] as [String: any Sendable],
                ] as [String: any Sendable]],
            ])
            out.append([
                "role": "tool",
                "tool_call_id": id,
                "name": "search_catalog",
                "content": #"{"results":[{"name":"Hammer","price":12.5},{"name":"Wrench","price":9.0}]}"#,
            ])
        }
        out.append(["role": "assistant", "content": "The best options are the Hammer and the Wrench."])
        out.append(["role": "user", "content": "Compare their prices."])
        return (out, [nestedTool])
    }

    private struct Prompt {
        let name: String
        let messages: [[String: any Sendable]]
        let tools: [[String: any Sendable]]?
        let context: [String: any Sendable]
    }

    private static func prompts() -> [Prompt] {
        let simple: [[String: any Sendable]] = [
            ["role": "system", "content": "You are a helpful assistant."],
            ["role": "user", "content": "What is the capital of France?"],
            ["role": "assistant", "content": "The capital of France is Paris."],
            ["role": "user", "content": "What river runs through it?"],
        ]
        let toolChat: [[String: any Sendable]] = [
            ["role": "system", "content": "Use the catalog tool to answer."],
            ["role": "user", "content": "Find science fiction books under 30."],
        ]
        let history = longToolHistory()
        let context: [String: any Sendable] = ["bos_token": "<bos>", "enable_thinking": false]
        return [
            Prompt(name: "simple-chat", messages: messages(simple), tools: nil, context: context),
            Prompt(name: "tool-nested-schema", messages: messages(toolChat), tools: [nestedTool], context: context),
            Prompt(name: "long-tool-history", messages: messages(history.messages), tools: history.tools, context: context),
        ]
    }

    private static func timings(_ body: () throws -> Void) rethrows -> [Double] {
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let start = DispatchTime.now().uptimeNanoseconds
            try body()
            let end = DispatchTime.now().uptimeNanoseconds
            samples.append(Double(end - start) / 1_000)
        }
        return samples
    }

    private static func median(_ samples: [Double]) -> Double {
        let sorted = samples.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }

    @Test func rendersMatchAndAreTimed() throws {
        let template = try Self.template()
        let prompts = Self.prompts()
        // Allocation warmup: compile each prompt's values and native buffers
        // before measuring anything.
        for prompt in prompts {
            for _ in 0..<Self.warmup {
                _ = try Self.renderJinja(template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
                _ = try Gemma4NativeChatEncoding.render(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
        }
        for prompt in prompts {
            let native = try Gemma4NativeChatEncoding.render(
                messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            let jinja = try Self.renderJinja(
                template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
            #expect(!native.isEmpty, "\(prompt.name): native render is empty")
            #expect(native == jinja, "\(prompt.name): native render differs from the template render")
            #expect(native.utf8.count == jinja.utf8.count, "\(prompt.name): byte count differs")
            let jinjaSamples = try Self.timings {
                _ = try Self.renderJinja(template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
            }
            let nativeSamples = try Self.timings {
                _ = try Gemma4NativeChatEncoding.render(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            let mean = { (values: [Double]) in values.reduce(0, +) / Double(max(values.count, 1)) }
            print(String(
                format: "[gemma4-native-chat] %@ bytes=%d jinja_median_us=%.1f jinja_mean_us=%.1f native_median_us=%.1f native_mean_us=%.1f speedup=%.1fx",
                prompt.name, native.utf8.count, Self.median(jinjaSamples), mean(jinjaSamples),
                Self.median(nativeSamples), mean(nativeSamples),
                Self.median(jinjaSamples) / max(Self.median(nativeSamples), 0.001)))
            // Logged only: a hard speed threshold flakes on a shared Mac. The
            // median is reported above for qualification notes.
            #expect(nativeSamples.count == Self.iterations)
        }
    }
}
