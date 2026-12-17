// Copyright © 2026 Eigen Labs.
import Foundation
import Testing

@testable import ProviderCore

/// Opt-in CPU-only paired benchmark of `DARKBLOOM_GEMMA4_NATIVE_ENCODER_FAST_RENDER`
/// against the parent native renderer, both verified byte-identical before any
/// timing. Run with `DARKBLOOM_GEMMA4_FAST_RENDER_BENCHMARK=1`.
@Suite("Gemma4 native chat fast renderer benchmark", .serialized)
struct Gemma4NativeChatEncodingFastRenderBenchmarkTests {
    private static let benchmarkEnvironmentKey = "DARKBLOOM_GEMMA4_FAST_RENDER_BENCHMARK"
    private static let iterations = 15
    private static let warmup = 3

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
                            "category": ["type": "string", "enum": ["books", "games", "tools"]] as [String: any Sendable],
                            "tags": ["type": "array", "items": ["type": "string"] as [String: any Sendable]] as [String: any Sendable],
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

    private static func wideTool(properties: Int) -> [String: any Sendable] {
        var props: [String: any Sendable] = [:]
        for index in 0..<properties {
            props["field_\(String(format: "%03d", index))"] = [
                "type": "string", "description": "Field \(index).",
                "enum": ["alpha", "beta", "gamma"],
            ] as [String: any Sendable]
        }
        return [
            "type": "function",
            "function": [
                "name": "wide_tool",
                "description": "A wide tool.",
                "parameters": [
                    "type": "object", "properties": props, "required": ["field_000"],
                ] as [String: any Sendable],
            ] as [String: any Sendable],
        ]
    }

    private static func longToolHistory(rounds: Int) -> (messages: [[String: any Sendable]], tools: [[String: any Sendable]]) {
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
        func sanitized(_ messages: [[String: any Sendable]]) -> [[String: any Sendable]] {
            messages.map { sanitizeMessageForJinja($0) as? [String: any Sendable] ?? $0 }
        }
        func sanitizedTools(_ tools: [[String: any Sendable]]?) -> [[String: any Sendable]]? {
            tools.map { $0.map { sanitizeForJinja($0) as? [String: any Sendable] ?? $0 } }
        }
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
        let context: [String: any Sendable] = ["bos_token": "<bos>", "enable_thinking": false]
        let history6 = longToolHistory(rounds: 6)
        let history40 = longToolHistory(rounds: 40)
        return [
            Prompt(name: "simple-chat", messages: sanitized(simple), tools: nil, context: context),
            Prompt(name: "tool-nested-schema", messages: sanitized(toolChat), tools: sanitizedTools([nestedTool]), context: context),
            Prompt(name: "tool-wide-32", messages: sanitized(toolChat), tools: sanitizedTools([wideTool(properties: 32)]), context: context),
            Prompt(name: "long-history-6", messages: sanitized(history6.messages), tools: sanitizedTools(history6.tools), context: context),
            Prompt(name: "long-history-40", messages: sanitized(history40.messages), tools: sanitizedTools(history40.tools), context: context),
        ]
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }

    @Test func pairedFastRenderBenchmarkWhenOptedIn() throws {
        guard ProcessInfo.processInfo.environment[Self.benchmarkEnvironmentKey] == "1" else { return }
        for prompt in Self.prompts() {
            for _ in 0..<Self.warmup {
                _ = try Gemma4NativeChatEncoder.render(
                    messages: prompt.messages, tools: prompt.tools,
                    additionalContext: prompt.context, fastRender: false)
                _ = try Gemma4NativeChatEncoder.render(
                    messages: prompt.messages, tools: prompt.tools,
                    additionalContext: prompt.context, fastRender: true)
            }
            let parentOutput = try Gemma4NativeChatEncoder.render(
                messages: prompt.messages, tools: prompt.tools,
                additionalContext: prompt.context, fastRender: false)
            let fastOutput = try Gemma4NativeChatEncoder.render(
                messages: prompt.messages, tools: prompt.tools,
                additionalContext: prompt.context, fastRender: true)
            #expect(Array(parentOutput.utf8) == Array(fastOutput.utf8), "\(prompt.name)")
            var parentSamples: [Double] = []
            var fastSamples: [Double] = []
            parentSamples.reserveCapacity(Self.iterations)
            fastSamples.reserveCapacity(Self.iterations)
            for index in 0..<Self.iterations {
                if index % 2 == 0 {
                    let start = DispatchTime.now().uptimeNanoseconds
                    _ = try Gemma4NativeChatEncoder.render(
                        messages: prompt.messages, tools: prompt.tools,
                        additionalContext: prompt.context, fastRender: false)
                    parentSamples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000)
                    let fastStart = DispatchTime.now().uptimeNanoseconds
                    _ = try Gemma4NativeChatEncoder.render(
                        messages: prompt.messages, tools: prompt.tools,
                        additionalContext: prompt.context, fastRender: true)
                    fastSamples.append(Double(DispatchTime.now().uptimeNanoseconds - fastStart) / 1_000)
                } else {
                    let fastStart = DispatchTime.now().uptimeNanoseconds
                    _ = try Gemma4NativeChatEncoder.render(
                        messages: prompt.messages, tools: prompt.tools,
                        additionalContext: prompt.context, fastRender: true)
                    fastSamples.append(Double(DispatchTime.now().uptimeNanoseconds - fastStart) / 1_000)
                    let start = DispatchTime.now().uptimeNanoseconds
                    _ = try Gemma4NativeChatEncoder.render(
                        messages: prompt.messages, tools: prompt.tools,
                        additionalContext: prompt.context, fastRender: false)
                    parentSamples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000)
                }
            }
            let parentMedian = Self.median(parentSamples)
            let fastMedian = Self.median(fastSamples)
            print(String(
                format: "[gemma4-fast-render] %@ bytes=%d parent_median_us=%.2f fast_median_us=%.2f speedup=%.2fx parity=true",
                prompt.name, parentOutput.utf8.count, parentMedian, fastMedian,
                parentMedian / max(fastMedian, 0.001)))
            #expect(parentSamples.count == Self.iterations)
            #expect(fastSamples.count == Self.iterations)
        }
    }
}
