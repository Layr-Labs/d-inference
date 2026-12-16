// Copyright © 2026 Eigen Labs.
import Crypto
import Darwin
import Foundation
import Jinja
import MLXLMCommon
import Testing

@testable import ProviderCore

/// CPU-only microbenchmark of `Gemma4NativeChatEncoding` beside the served
/// template's swift-jinja render: simple chat, a tool declaration with a
/// nested schema, a long tool history, multimodal/VLM content parts, a
/// production-shaped long agentic prompt, a second pinned template render and
/// the production token path through a synthetic Gemma tokenizer directory
/// (`LocalTokenizerLoader` with `DARKBLOOM_GEMMA4_NATIVE_ENCODER` off, shadow
/// and on), plus a retained-heap allocation proxy measured with
/// `malloc_zone_statistics` on the default malloc zone. No model weights,
/// real tokenizer files, Metal or GPUs. Metrics are logged as lab
/// measurements on whatever host runs the suite; the only hard checks are
/// token/render equality, non-empty output and sample counts (no wall-clock
/// threshold that could flake on a loaded Mac). Numbers are not production
/// measurements.
@Suite("Gemma4 native chat encoder benchmark", .serialized)
struct Gemma4NativeChatEncodingBenchmarkTests {
    private static let modelType = "gemma4"
    private static let templateSHA256 =
        "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413"
    private static let templateByteCount = 16934
    private static let nonQATTemplateSHA256 =
        "85a08664d16d8f3be4416c92427b3ac10df1024ac566cc0b4bc3bab409393f98"
    private static let nonQATTemplateByteCount = 16448
    private static let flagKey = "DARKBLOOM_GEMMA4_NATIVE_ENCODER"
    private static let iterations = 15
    private static let warmup = 3
    private static let tokenIterations = 9
    private static let tokenWarmup = 2
    private static let allocationRetained = 16
    private static let allocationTrials = 3
    private static let tokenAllocationRetained = 8
    private static let tokenAllocationTrials = 2

    private static func fixture(_ name: String, _ ext: String?) throws -> Data {
        let url = try #require(Bundle.module.url(
            forResource: name, withExtension: ext, subdirectory: "Fixtures/Gemma4"))
        return try Data(contentsOf: url)
    }

    private static func compiledTemplate(
        resource: String, expectedSHA256: String, expectedByteCount: Int
    ) throws -> Template {
        let data = try fixture(resource, "jinja")
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(digest == expectedSHA256)
        #expect(data.count == expectedByteCount)
        let source = try #require(String(data: data, encoding: .utf8))
        let prepared = HFTemplateFilters.bindingFilters(
            in: NemotronTemplateFilters.bindingFilters(
                in: normalizeSwiftJinjaTemplate(renderingToolArgumentNulls(source)), modelType: modelType),
            modelType: modelType, environment: [:])
        return try Template(prepared, with: .init(lstripBlocks: true, trimBlocks: true))
    }

    private static func template() throws -> Template {
        try compiledTemplate(
            resource: "chat_template", expectedSHA256: templateSHA256,
            expectedByteCount: templateByteCount)
    }

    private static func nonQATTemplateSource() throws -> String {
        let data = try fixture("chat_template_nonqat", "jinja")
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(digest == nonQATTemplateSHA256)
        #expect(data.count == nonQATTemplateByteCount)
        return try #require(String(data: data, encoding: .utf8))
    }

    private static func nonQATTemplate() throws -> Template {
        try compiledTemplate(
            resource: "chat_template_nonqat", expectedSHA256: nonQATTemplateSHA256,
            expectedByteCount: nonQATTemplateByteCount)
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

    private static func timings(count: Int = iterations, _ body: () throws -> Void) rethrows -> [Double] {
        var samples: [Double] = []
        samples.reserveCapacity(count)
        for _ in 0..<count {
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

    private static func percentile(_ samples: [Double], _ fraction: Double) -> Double {
        let sorted = samples.sorted()
        guard !sorted.isEmpty else { return 0 }
        let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * fraction).rounded())))
        return sorted[index]
    }

    // MARK: - Allocation proxy (macOS malloc default zone)

    private struct ZoneStats {
        let sizeInUse: Int
        let blocksInUse: Int
    }

    private static func zoneStats() -> ZoneStats {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(malloc_default_zone(), &stats)
        return ZoneStats(sizeInUse: Int(stats.size_in_use), blocksInUse: Int(stats.blocks_in_use))
    }

    /// Retained-heap proxy for one `body` result: median over `trials` batches
    /// of `count` results held alive together of the `malloc_default_zone`
    /// `size_in_use`/`blocks_in_use` delta divided by `count`. It includes the
    /// Swift value's own storage and allocator rounding; it excludes transient
    /// buffers freed before the batch ends. Logged only; never asserted.
    private static func retainedHeapPerValue<T>(
        count: Int, trials: Int, _ body: () throws -> T
    ) rethrows -> (bytes: Double, blocks: Double) {
        var byteSamples: [Double] = []
        var blockSamples: [Double] = []
        byteSamples.reserveCapacity(trials)
        blockSamples.reserveCapacity(trials)
        for _ in 0..<trials {
            let before = zoneStats()
            var held: [T] = []
            held.reserveCapacity(count)
            for _ in 0..<count {
                held.append(try body())
            }
            let after = zoneStats()
            withExtendedLifetime(held) {
                byteSamples.append(Double(after.sizeInUse - before.sizeInUse) / Double(count))
                blockSamples.append(Double(after.blocksInUse - before.blocksInUse) / Double(count))
            }
        }
        return (median(byteSamples), median(blockSamples))
    }

    // MARK: - Production-shaped prompts

    private static func mediaConversation() -> [[String: any Sendable]] {
        [
            [
                "role": "system",
                "content": "You are a multimodal assistant. Describe images, audio and video in one or two sentences.",
            ],
            [
                "role": "user",
                "content": [
                    ["type": "text", "text": "What is in these attachments? "] as [String: any Sendable],
                    ["type": "image"] as [String: any Sendable],
                    ["type": "audio"] as [String: any Sendable],
                ] as [any Sendable],
            ],
            [
                "role": "assistant",
                "content": "The image shows a red bicycle by a river; the audio is a short bell chime.",
            ],
            [
                "role": "user",
                "content": [
                    ["type": "text", "text": "Now compare them with this clip and photo. "] as [String: any Sendable],
                    ["type": "video"] as [String: any Sendable],
                    ["type": "text", "text": " and "] as [String: any Sendable],
                    ["type": "image"] as [String: any Sendable],
                ] as [any Sendable],
            ],
        ]
    }

    private static func longSystemPrompt() -> String {
        var lines: [String] = [
            "You are a production assistant operating inside an enterprise workflow with strict tool use."
        ]
        for index in 0..<48 {
            lines.append(
                "Policy \(index): prefer verified tool results, cite the source field, keep the final answer concise, never expose credentials, internal identifiers or hidden reasoning, and ask one clarifying question when a required argument is ambiguous. (policy-\(index))"
            )
        }
        return lines.joined(separator: "\n")
    }

    private static func productionTools() -> [[String: any Sendable]] {
        let names = [
            "search_catalog", "get_inventory", "create_order", "update_order",
            "list_shipments", "schedule_pickup", "refund_payment", "fetch_policy",
        ]
        return names.enumerated().map { index, name in
            [
                "type": "function",
                "function": [
                    "name": name,
                    "description": "Production tool \(name) for the catalog and ordering workflow (group \(index)).",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "query": [
                                "type": "string",
                                "description": "Search text or identifier for \(name).",
                            ] as [String: any Sendable],
                            "filters": [
                                "type": "object",
                                "description": "Narrow the tool call.",
                                "properties": [
                                    "category": [
                                        "type": "string",
                                        "enum": ["books", "games", "tools", "outdoors", "garden"],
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
                            "cursor": [
                                "type": "string",
                                "description": "Opaque pagination cursor returned by the previous call.",
                            ] as [String: any Sendable],
                        ] as [String: any Sendable],
                        "required": ["query"],
                    ] as [String: any Sendable],
                ] as [String: any Sendable],
            ] as [String: any Sendable]
        }
    }

    private static func productionLongAgentic() -> (
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]
    ) {
        let tools = productionTools()
        let names = ["search_catalog", "get_inventory", "create_order", "list_shipments"]
        var out: [[String: any Sendable]] = [
            ["role": "system", "content": longSystemPrompt()],
            [
                "role": "user",
                "content": "I need to restock the workshop and ship two orders. Use the tools, then summarize the cost.",
            ],
        ]
        for round in 0..<10 {
            let name = names[round % names.count]
            let id = "call_prod_\(round)"
            let arguments: [String: any Sendable] = [
                "query": "production round \(round) \(name)",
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
                        "name": name,
                        "arguments": arguments,
                    ] as [String: any Sendable],
                ] as [String: any Sendable]],
            ])
            out.append([
                "role": "tool",
                "tool_call_id": id,
                "name": name,
                "content": #"{"results":[{"name":"Hammer","price":12.5,"stock":14},{"name":"Wrench","price":9.0,"stock":7}],"cursor":"page_\#(round)"}"#,
            ])
        }
        out.append(["role": "assistant", "content": "The workshop restock costs 21.5 and both orders are queued."])
        out.append(["role": "user", "content": "Give me the final summary in three bullets."])
        return (out, tools)
    }

    private static func productionPrompts() -> [Prompt] {
        let context: [String: any Sendable] = ["bos_token": "<bos>", "enable_thinking": false]
        let agentic = productionLongAgentic()
        return [
            Prompt(name: "vlm-media-multi-turn", messages: mediaConversation(), tools: nil, context: context),
            Prompt(
                name: "production-long-agentic", messages: agentic.messages, tools: agentic.tools,
                context: context),
        ]
    }

    private static func normalized(_ prompt: Prompt) throws -> Prompt {
        let context = ChatTemplateFixContext(modelType: modelType)
        return Prompt(
            name: prompt.name,
            messages: try ChatTemplateFixes.normalizeMessages(prompt.messages, context: context),
            tools: ChatTemplateFixes.normalizeTools(prompt.tools, context: context),
            context: prompt.context)
    }

    // MARK: - Synthetic production tokenizer directory

    private static func tokenizerDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemma4-native-chat-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var vocabulary: [String: Int] = ["<unk>": 0, "<bos>": 1, "<eos>": 2]
        for value in 32...126 {
            vocabulary[String(UnicodeScalar(value)!)] = vocabulary.count
        }
        let added: [[String: Any]] = [
            ["id": 0, "content": "<unk>", "special": true],
            ["id": 1, "content": "<bos>", "special": true],
            ["id": 2, "content": "<eos>", "special": true],
        ]
        let config: [String: Any] = [
            "tokenizer_class": "GemmaTokenizer",
            "processor_class": "Gemma4Processor",
            "unk_token": "<unk>",
            "bos_token": "<bos>",
            "eos_token": "<eos>",
            "clean_up_tokenization_spaces": false,
        ]
        let model: [String: Any] = [
            "type": "BPE",
            "vocab": vocabulary,
            "merges": [String](),
            "unk_token": "<unk>",
        ]
        let decoder: [String: Any] = ["type": "Fuse"]
        let data: [String: Any] = [
            "model": model,
            "added_tokens": added,
            "decoder": decoder,
        ]
        let modelConfig: [String: Any] = [
            "model_type": "gemma4",
            "architectures": ["Gemma4ForConditionalGeneration"],
        ]
        try JSONSerialization.data(withJSONObject: config).write(
            to: directory.appendingPathComponent("tokenizer_config.json"))
        try JSONSerialization.data(withJSONObject: data).write(
            to: directory.appendingPathComponent("tokenizer.json"))
        try JSONSerialization.data(withJSONObject: modelConfig).write(
            to: directory.appendingPathComponent("config.json"))
        try fixture("chat_template", "jinja").write(to: directory.appendingPathComponent("chat_template.jinja"))
        return directory
    }

    private static func tokenEnvironment(_ mode: String, verify: String? = "0") -> [String: String] {
        var environment = [flagKey: mode, "DARKBLOOM_TTFT_PROMPT_CACHE": "0"]
        if let verify {
            environment["DARKBLOOM_GEMMA4_NATIVE_ENCODER_VERIFY"] = verify
        }
        return environment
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

    /// Production-shaped VLM/media prompt and a ~10-30 KB long agentic prompt
    /// (long system block + eight tool schemas + ten tool rounds): native and
    /// template renders must agree byte for byte, then both are timed (median
    /// and p95, logged only).
    @Test func productionShapedPromptsMatchAndAreTimed() throws {
        let template = try Self.template()
        let prompts = try Self.productionPrompts().map { try Self.normalized($0) }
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
                format: "[gemma4-native-chat] %@ bytes=%d jinja_median_us=%.1f jinja_p95_us=%.1f jinja_mean_us=%.1f native_median_us=%.1f native_p95_us=%.1f native_mean_us=%.1f speedup=%.1fx",
                prompt.name, native.utf8.count, Self.median(jinjaSamples), Self.percentile(jinjaSamples, 0.95),
                mean(jinjaSamples), Self.median(nativeSamples), Self.percentile(nativeSamples, 0.95),
                mean(nativeSamples), Self.median(jinjaSamples) / max(Self.median(nativeSamples), 0.001)))
            #expect(jinjaSamples.count == Self.iterations)
            #expect(nativeSamples.count == Self.iterations)
        }
    }

    /// Retained-heap allocation proxy for the production-shaped prompts
    /// (`malloc_default_zone` `size_in_use`/`blocks_in_use` delta per retained
    /// rendered prompt; logged only). Excludes transient render buffers.
    @Test func renderRetainedHeapAllocationIsLogged() throws {
        let template = try Self.template()
        let prompts = try Self.productionPrompts().map { try Self.normalized($0) }
        for prompt in prompts {
            for _ in 0..<Self.warmup {
                _ = try Self.renderJinja(template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
                _ = try Gemma4NativeChatEncoding.render(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            let native = try Gemma4NativeChatEncoding.render(
                messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            let jinja = try Self.renderJinja(
                template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
            #expect(!native.isEmpty, "\(prompt.name): native render is empty")
            #expect(native.utf8.count == jinja.utf8.count, "\(prompt.name): byte count differs")
            let nativeHeap = try Self.retainedHeapPerValue(
                count: Self.allocationRetained, trials: Self.allocationTrials
            ) {
                try Gemma4NativeChatEncoding.render(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            let jinjaHeap = try Self.retainedHeapPerValue(
                count: Self.allocationRetained, trials: Self.allocationTrials
            ) {
                try Self.renderJinja(template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
            }
            print(String(
                format: "[gemma4-native-chat-alloc] %@ rendered_utf8_bytes=%d native_retained_bytes_per_prompt=%.1f native_blocks_per_prompt=%.2f jinja_retained_bytes_per_prompt=%.1f jinja_blocks_per_prompt=%.2f batch=%dx%d (retained malloc_default_zone delta, median; lab measurement, excludes transient peak)",
                prompt.name, native.utf8.count, nativeHeap.bytes, nativeHeap.blocks,
                jinjaHeap.bytes, jinjaHeap.blocks, Self.allocationRetained, Self.allocationTrials))
        }
    }

    /// Second pinned template fixture (`chat_template_nonqat.jinja`, sha256
    /// `85a08664…`, 16448 bytes): the non-qat renderer variant
    /// (`Gemma4NativeChatEncoding.render(..., template: .nonQAT)`) must match
    /// the non-qat swift-jinja template byte for byte on a prompt with a
    /// nested tool schema, tool round trip and an image content part, then
    /// both are timed (median and p95, logged only).
    @Test func secondPinnedTemplateIsTimed() throws {
        let source = try Self.nonQATTemplateSource()
        #expect(Gemma4NativeChatEncoder.supportsTemplate(source), "non-qat template is not recognized")
        #expect(Gemma4NativeChatEncoder.template(for: source) == .nonQAT)
        let template = try Self.nonQATTemplate()
        let context: [String: any Sendable] = ["bos_token": "<bos>", "enable_thinking": false]
        let prompt = try Self.normalized(Prompt(
            name: "nonqat-nested-tool-media",
            messages: [
                ["role": "system", "content": "You are a helpful assistant."],
                ["role": "user", "content": "Find the best tools in the catalog for me."],
                [
                    "role": "assistant",
                    "content": NSNull(),
                    "tool_calls": [[
                        "id": "call_nonqat",
                        "type": "function",
                        "function": [
                            "name": "search_catalog",
                            "arguments": [
                                "query": "tools",
                                "filters": ["category": "tools"] as [String: any Sendable],
                                "limit": 5,
                            ] as [String: any Sendable],
                        ] as [String: any Sendable],
                    ] as [String: any Sendable]],
                ],
                [
                    "role": "tool",
                    "tool_call_id": "call_nonqat",
                    "name": "search_catalog",
                    "content": #"{"results":[{"name":"Hammer","price":12.5}]}"#,
                ],
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": "Compare this with the photo. "] as [String: any Sendable],
                        ["type": "image"] as [String: any Sendable],
                    ] as [any Sendable],
                ],
            ],
            tools: [Self.nestedTool],
            context: context))
        for _ in 0..<Self.warmup {
            _ = try Self.renderJinja(
                template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
            _ = try Gemma4NativeChatEncoding.render(
                messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context,
                template: .nonQAT)
        }
        let native = try Gemma4NativeChatEncoding.render(
            messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context,
            template: .nonQAT)
        let jinja = try Self.renderJinja(
            template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
        #expect(!native.isEmpty, "non-qat native render is empty")
        #expect(native == jinja, "non-qat native render differs from the non-qat template render")
        #expect(native.utf8.count == jinja.utf8.count, "non-qat byte count differs")
        let jinjaSamples = try Self.timings {
            _ = try Self.renderJinja(
                template, messages: prompt.messages, tools: prompt.tools, context: prompt.context)
        }
        let nativeSamples = try Self.timings {
            _ = try Gemma4NativeChatEncoding.render(
                messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context,
                template: .nonQAT)
        }
        print(String(
            format: "[gemma4-native-chat] nonqat-nested-tool-media bytes=%d jinja_median_us=%.1f jinja_p95_us=%.1f native_median_us=%.1f native_p95_us=%.1f speedup=%.1fx",
            native.utf8.count, Self.median(jinjaSamples), Self.percentile(jinjaSamples, 0.95),
            Self.median(nativeSamples), Self.percentile(nativeSamples, 0.95),
            Self.median(jinjaSamples) / max(Self.median(nativeSamples), 0.001)))
        #expect(jinjaSamples.count == Self.iterations)
        #expect(nativeSamples.count == Self.iterations)
    }

    /// End-to-end production token path through `LocalTokenizerLoader` on a
    /// synthetic Gemma tokenizer directory: `off`, `shadow` and `on` must
    /// produce identical token arrays (and so must default-verification `on`,
    /// whose first four prompts run synchronous template verification).
    /// Timings use `DARKBLOOM_GEMMA4_NATIVE_ENCODER_VERIFY=0` so the sampled
    /// verification renders do not pollute the served path; they are logged as
    /// medians/p95 and speedup with no wall-clock threshold.
    @Test func productionTokenPathOffOnShadowTimingsAndEquality() async throws {
        let directory = try Self.tokenizerDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try await LocalTokenizerLoader(environment: Self.tokenEnvironment("off")).load(from: directory)
        let shadow = try await LocalTokenizerLoader(environment: Self.tokenEnvironment("shadow")).load(from: directory)
        let on = try await LocalTokenizerLoader(environment: Self.tokenEnvironment("on")).load(from: directory)
        let onVerified = try await LocalTokenizerLoader(
            environment: Self.tokenEnvironment("on", verify: nil)).load(from: directory)
        let prompts = try Self.productionPrompts().map { try Self.normalized($0) }

        var expectedTokens: [String: [Int]] = [:]
        for prompt in prompts {
            let expected = try off.applyChatTemplate(
                messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            #expect(!expected.isEmpty, "\(prompt.name): off token array is empty")
            #expect(try shadow.applyChatTemplate(
                messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context) == expected,
                "\(prompt.name): shadow differs from off")
            #expect(try on.applyChatTemplate(
                messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context) == expected,
                "\(prompt.name): on differs from off")
            #expect(try onVerified.applyChatTemplate(
                messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context) == expected,
                "\(prompt.name): on with default verification differs from off")
            expectedTokens[prompt.name] = expected
        }

        for prompt in prompts {
            for _ in 0..<Self.tokenWarmup {
                _ = try off.applyChatTemplate(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
                _ = try shadow.applyChatTemplate(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
                _ = try on.applyChatTemplate(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            let offSamples = try Self.timings(count: Self.tokenIterations) {
                _ = try off.applyChatTemplate(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            let shadowSamples = try Self.timings(count: Self.tokenIterations) {
                _ = try shadow.applyChatTemplate(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            let onSamples = try Self.timings(count: Self.tokenIterations) {
                _ = try on.applyChatTemplate(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            let tokenCount = expectedTokens[prompt.name]?.count ?? 0
            print(String(
                format: "[gemma4-native-chat-token-path] %@ tokens=%d off_median_us=%.1f off_p95_us=%.1f shadow_median_us=%.1f shadow_p95_us=%.1f on_median_us=%.1f on_p95_us=%.1f speedup_on_vs_off=%.2fx (VERIFY=0; lab measurement, synthetic tokenizer, no threshold)",
                prompt.name, tokenCount, Self.median(offSamples), Self.percentile(offSamples, 0.95),
                Self.median(shadowSamples), Self.percentile(shadowSamples, 0.95),
                Self.median(onSamples), Self.percentile(onSamples, 0.95),
                Self.median(offSamples) / max(Self.median(onSamples), 0.001)))
            #expect(offSamples.count == Self.tokenIterations)
            #expect(shadowSamples.count == Self.tokenIterations)
            #expect(onSamples.count == Self.tokenIterations)

            let onHeap = try Self.retainedHeapPerValue(
                count: Self.tokenAllocationRetained, trials: Self.tokenAllocationTrials
            ) {
                try on.applyChatTemplate(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            let offHeap = try Self.retainedHeapPerValue(
                count: Self.tokenAllocationRetained, trials: Self.tokenAllocationTrials
            ) {
                try off.applyChatTemplate(
                    messages: prompt.messages, tools: prompt.tools, additionalContext: prompt.context)
            }
            print(String(
                format: "[gemma4-native-chat-token-path-alloc] %@ tokens=%d on_retained_bytes_per_prompt=%.1f off_retained_bytes_per_prompt=%.1f batch=%dx%d (retained malloc_default_zone delta of token arrays, median; lab measurement, excludes transient peak)",
                prompt.name, tokenCount, onHeap.bytes, offHeap.bytes,
                Self.tokenAllocationRetained, Self.tokenAllocationTrials))
        }
    }
}
