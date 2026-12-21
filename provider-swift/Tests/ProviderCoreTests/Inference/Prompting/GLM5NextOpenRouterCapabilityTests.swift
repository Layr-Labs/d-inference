// Copyright © 2026 Eigen Labs.
//
// OpenRouter capability requests on GLM-5.3-Flash through the production
// scheduler and OpenAI service: the shipped chat template rendered by
// Swift-Jinja, the serving thinking tokenizer and a scripted CBv2 engine in
// place of the model. No weights or GPU; what the model says is scripted, what
// the provider renders, withholds, validates and exposes is real.

import Foundation
import Jinja
import MLXLMCommon
import MLXLMServer
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// Renders the shipped GLM template; one token per scalar, one per marker.
private struct GLMTemplateTokenizer: MLXLMCommon.Tokenizer {
    static let markers: [String: Int] = [
        "<|endoftext|>": 154820, "[gMASK]": 154822, "<sop>": 154824, "<|system|>": 154826,
        "<|user|>": 154827, "<|assistant|>": 154828, "<|observation|>": 154829,
        "<think>": 154841, "</think>": 154842, "<tool_call>": 154843, "</tool_call>": 154844,
        "<arg_key>": 154847, "</arg_key>": 154848, "<arg_value>": 154849, "</arg_value>": 154850,
    ]
    let template: Template
    let rendered: PromptCapture

    var bosToken: String? { nil }
    var eosToken: String? { "<|endoftext|>" }
    var unknownToken: String? { nil }
    func convertTokenToId(_ token: String) -> Int? { Self.markers[token] }
    func convertIdToToken(_ id: Int) -> String? { Self.markers.first { $0.value == id }?.key }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        var ids: [Int] = []
        var rest = Substring(text)
        while let first = rest.first {
            if let marker = Self.markers.keys.first(where: { rest.hasPrefix($0) }) {
                ids.append(Self.markers[marker]!)
                rest = rest.dropFirst(marker.count)
            } else {
                ids.append(contentsOf: String(first).unicodeScalars.map { Int($0.value) })
                rest = rest.dropFirst()
            }
        }
        return ids
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        tokenIds.map { id in convertIdToToken(id) ?? Unicode.Scalar(id).map { String($0) } ?? "" }.joined()
    }

    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        var values: [String: Jinja.Value] = [
            "messages": try .init(any: messages), "add_generation_prompt": .boolean(true),
        ]
        if let tools { values["tools"] = try .init(any: tools) }
        for (key, value) in additionalContext ?? [:] { values[key] = try .init(any: value) }
        let prompt = try template.render(values)
        rendered.record(prompt)
        return encode(text: prompt, addSpecialTokens: false)
    }
}

private final class PromptCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    var prompts: [String] { lock.withLock { values } }
    func record(_ prompt: String) { lock.withLock { values.append(prompt) } }
}

/// The model: one scripted completion per request, then a stop token.
private final class ScriptedGLMEngine: CBv2Engine, @unchecked Sendable {
    let output: [String]
    let finish: CBv2FinishReason
    private let lock = NSLock()
    private var submitted: [CBv2Request] = []
    init(output: [String], finish: CBv2FinishReason = .stop) {
        self.output = output
        self.finish = finish
    }
    /// What a native-tracked engine decides for each submission
    /// (`EngineV2Bridge.nativeOutputControlRefusal`); nil admits it. GLM's
    /// engine captures logprobs (`EngineV2.acceptsLogprobRows`); MiMo's does not.
    func nativeRefusals(capturesLogprobs: Bool) -> [String?] {
        lock.withLock { submitted }.map {
            EngineV2Bridge.nativeOutputControlRefusal(nativeTracked: true, capturesLogprobs: capturesLogprobs,
                topLogprobs: $0.sampling.topLogprobs, constrained: $0.tokenConstraint != nil)
        }
    }
    func submit(_ request: CBv2Request) throws -> AsyncStream<CBv2Event> {
        lock.withLock { submitted.append(request) }
        let (stream, continuation) = AsyncStream<CBv2Event>.makeStream()
        for (index, text) in output.enumerated() {
            continuation.yield(.delta(text: text, tokens: [1000 + index], logprobs: nil))
        }
        continuation.yield(.finished(reason: finish,
            usage: CBv2Usage(promptTokens: request.promptTokens.count, completionTokens: output.count)))
        continuation.finish()
        return stream
    }
    func cancel(_ id: CBv2RequestID) {}
    func capacity() -> CBv2CapacitySnapshot {
        CBv2CapacitySnapshot(activeRequests: 0, waitingRequests: 0, kvBytesInUse: 0,
            kvBytesCapacity: 0, activeTokens: 0)
    }
    func shutdown() async {}
}

/// One served response as an OpenAI client reassembles its SSE frames.
private struct ServedResponse {
    var content = ""
    var reasoning = ""
    var toolCalls: [(name: String, arguments: String)] = []
    var finishReason: String?
    /// Delta kinds in arrival order ("reasoning", "content", "tool").
    var order: [String] = []
    var error: (any Error)?
    /// When the provider first recorded generated but withheld output.
    var firstWithheldOutputAt: ContinuousClock.Instant?
    /// GLM's native engine's output-control decision for each submission.
    var nativeRefusals: [String?] = []
    /// The same decision by a native engine that does not capture logprobs (MiMo).
    var nonCapturingNativeRefusals: [String?] = []
    /// Every SSE frame as sent.
    var frames: [String] = []
}

@Suite("GLM-5.3-Flash OpenRouter capability requests")
struct GLM5NextOpenRouterCapabilityTests {
    static let model = "glm-5.3-flash"
    /// The schema of `m5-proof/or_proof.py` `JSON_SCHEMA` (structured outputs).
    static var weatherReportSchema: [String: Any] { [
        "type": "object", "additionalProperties": false,
        "required": ["city", "temperature_f", "conditions"],
        "properties": [
            "city": ["type": "string"], "temperature_f": ["type": "integer"],
            "conditions": ["type": "string", "enum": ["sunny", "cloudy", "rain", "snow", "windy"]],
        ] as [String: Any],
    ] }
    static let austin = #"{"city":"Austin","temperature_f":75,"conditions":"sunny"}"#

    private static func shippedTemplate() throws -> Template {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let source = try String(contentsOf: root.appendingPathComponent(
            "fixtures/prompt-contract/glm53-flash/eigenlabs-chat_template.jinja"), encoding: .utf8)
        let served = NemotronTemplateFilters.bindingFilters(
            in: normalizeSwiftJinjaTemplate(source), modelType: "glm5_next")
        return try Template(served, with: .init(lstripBlocks: true, trimBlocks: true))
    }

    static func jsonObjectBody() -> [String: Any] {
        ["model": model, "stream": true, "max_tokens": 2048, "response_format": ["type": "json_object"],
         "messages": [["role": "user", "content":
            "Return a JSON object with keys city, temperature_f and conditions for a sunny 75F day in Austin."]]]
    }

    static func jsonSchemaBody() -> [String: Any] {
        ["model": model, "stream": true, "max_tokens": 2048,
         "response_format": ["type": "json_schema", "json_schema": [
            "name": "weather_report", "strict": true, "schema": weatherReportSchema] as [String: Any]],
         "messages": [["role": "user", "content": "Report the weather for a sunny 75F day in Austin."]]]
    }

    /// Serve `body` as the coordinator relay does: the provider decode, the
    /// model's reasoning parser, a forced stream, the OpenAI service and the
    /// scheduler over a GLM slot whose model says `output`.
    fileprivate func serve(_ body: [String: Any], output: [String], finish: CBv2FinishReason = .stop,
               prompts: PromptCapture = PromptCapture(),
               logprobs: EngineV2LogprobsPlumbing? = nil) async throws -> ServedResponse {
        let data = try JSONSerialization.data(withJSONObject: body)
        var request = try ProviderLoop.decodeOpenAIRequest(data, modelType: "glm5_next")
        request.reasoningParser = ProviderLoop.inferReasoningParser(for: "glm5_next")
        request.stream = true
        let controls = ProviderLoop.extractChatTemplateControls(from: data)
        let tokenizer = TokenizerHandle(try GLM5NextThinkingTokenizer(
            base: GLMTemplateTokenizer(template: try Self.shippedTemplate(), rendered: prompts)))
        let engine = ScriptedGLMEngine(output: output, finish: finish)
        let bridge = EngineV2Bridge(engine: engine,
            modelId: Self.model, tokenizer: tokenizer, eosTokenIds: [154820, 154827, 154829],
            kvBytesPerToken: 0)
        let usage = EngineV2RequestUsageSignal()
        let scheduler = MultiModelBatchSchedulerEngine(
            registryProvider: { @Sendable in
                [Self.model: .init(tokenizer: tokenizer, modelType: "glm5_next", engineV2Bridge: bridge)]
            },
            defaultMaxTokens: 2048, templateControls: controls, engineV2Logprobs: logprobs,
            engineV2Usage: usage)
        var served = ServedResponse()
        do {
            for try await frame in try await MLXOpenAIService(engine: scheduler)
                .streamChatCompletionFrames(request: request)
            {
                served.frames.append(frame)
                guard frame.hasPrefix("data: {"),
                    let chunk = try JSONSerialization.jsonObject(
                        with: Data(frame.dropFirst(6).utf8)) as? [String: Any],
                    let choice = (chunk["choices"] as? [[String: Any]])?.first
                else { continue }
                let delta = choice["delta"] as? [String: Any] ?? [:]
                if let text = delta["reasoning_content"] as? String, !text.isEmpty {
                    served.reasoning += text
                    served.order.append("reasoning")
                }
                if let text = delta["content"] as? String, !text.isEmpty {
                    served.content += text
                    served.order.append("content")
                }
                for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                    let function = call["function"] as? [String: Any] ?? [:]
                    if let name = function["name"] as? String {
                        served.toolCalls.append((name, function["arguments"] as? String ?? ""))
                    } else if let fragment = function["arguments"] as? String, !served.toolCalls.isEmpty {
                        served.toolCalls[served.toolCalls.count - 1].arguments += fragment
                    }
                    served.order.append("tool")
                }
                if let reason = choice["finish_reason"] as? String { served.finishReason = reason }
            }
        } catch {
            served.error = error
        }
        served.firstWithheldOutputAt = usage.firstWithheldOutputAt
        served.nativeRefusals = engine.nativeRefusals(capturesLogprobs: true)
        served.nonCapturingNativeRefusals = engine.nativeRefusals(capturesLogprobs: false)
        return served
    }

    // MARK: - response_format

    /// OpenRouter's `response-format-json-object` and `structured-output`
    /// shapes. GLM refused both with 400 before rendering; now the service's
    /// JSON instruction renders through the shipped template, the reasoning
    /// streams, and the answer is exposed once, validated and without the
    /// fences the model added.
    @Test(arguments: ["json_object", "json_schema"])
    func openRouterJSONRequestIsServedWithAValidatedAnswer(format: String) async throws {
        let body = format == "json_object" ? Self.jsonObjectBody() : Self.jsonSchemaBody()
        let prompts = PromptCapture()
        let served = try await serve(body, output: [
            "The user wants Austin's weather", " as one JSON object.</think>",
            "```json\n{\"city\": \"Austin\",", " \"temperature_f\": 75, \"conditions\": \"sunny\"}\n```",
        ], prompts: prompts)
        #expect(served.error == nil)
        #expect(served.reasoning == "The user wants Austin's weather as one JSON object.")
        let value = try #require(try JSONSerialization.jsonObject(with: Data(served.content.utf8)) as? [String: Any])
        #expect(value["city"] as? String == "Austin" && value["temperature_f"] as? Int == 75
            && value["conditions"] as? String == "sunny")
        // Reasoning streamed first; the answer left once, after validation.
        #expect(served.order.last == "content" && served.order.filter { $0 == "content" }.count == 1)
        #expect(served.finishReason == "stop")
        // No sampler constraint or logprobs: GLM's native engine admits it.
        #expect(served.nativeRefusals == [nil])
        let prompt = try #require(prompts.prompts.first)
        #expect(prompt.contains("<|system|>You must respond with a single valid JSON"))
        #expect(prompt.hasSuffix("<|assistant|><think>"))
        if format == "json_schema" {
            #expect(prompt.contains("Schema name: weather_report."))
            #expect(prompt.contains(#""enum":["sunny","cloudy","rain","snow","windy"]"#))
        }
    }

    /// With thinking off the answer is the whole completion.
    @Test func thinkingOffJSONAnswerIsExposedOnce() async throws {
        var body = Self.jsonSchemaBody()
        body["reasoning"] = ["enabled": false]
        let prompts = PromptCapture()
        let served = try await serve(body, output: ["\n", Self.austin], prompts: prompts)
        #expect(served.error == nil && served.reasoning.isEmpty)
        #expect(served.content == Self.austin && served.order == ["content"])
        #expect(served.nativeRefusals == [nil])
        #expect(try #require(prompts.prompts.first).hasSuffix("<|assistant|><think>"))
        // The withheld answer still ends the pre-content interval when it is
        // generated, not when it validates (the relay's first-content deadline).
        #expect(served.firstWithheldOutputAt != nil)
    }

    /// In a JSON request an earlier assistant turn keeps the reasoning
    /// OpenRouter returns as `reasoning` or `reasoning_details`, rendered
    /// exactly as `reasoning_content`, although the service inserted its
    /// instruction turn after the leading system turns.
    @Test(arguments: [false, true])
    func jsonModeMultiTurnRendersReturnedReasoning(leadingSystem: Bool) async throws {
        let thought = "Austin is sunny at 75F; answer with one object."
        func prompt(_ reasoning: [String: Any]) async throws -> String {
            var assistant: [String: Any] = ["role": "assistant", "content": Self.austin]
            assistant.merge(reasoning) { _, added in added }
            var messages: [[String: Any]] = [
                ["role": "user", "content": "Weather in Austin as JSON."], assistant,
                ["role": "user", "content": "Again, as one JSON object."],
            ]
            if leadingSystem { messages.insert(["role": "system", "content": "Be terse."], at: 0) }
            var body = Self.jsonObjectBody()
            body["messages"] = messages
            let prompts = PromptCapture()
            let served = try await serve(body, output: ["Done.</think>", Self.austin], prompts: prompts)
            #expect(served.error == nil && served.content == Self.austin)
            return try #require(prompts.prompts.first)
        }
        let expected = try await prompt(["reasoning_content": thought])
        #expect(expected.contains("<think>\(thought)</think>"))
        #expect(expected.contains("<|system|>You must respond with a single valid JSON object."))
        for returned: [String: Any] in [
            ["reasoning": thought],
            ["reasoning_details": [["type": "reasoning.summary", "summary": "Weather."],
                                   ["type": "reasoning.text", "text": thought]]],
        ] {
            #expect(try await prompt(returned) == expected)
        }
    }

    /// A marker-only system turn is dropped before the JSON instruction is
    /// inserted, while the returned reasoning on the following assistant turn
    /// still renders like `reasoning_content`.
    @Test func jsonModeMarkerOnlySystemKeepsReturnedReasoning() async throws {
        let thought = "Austin is sunny at 75F; answer with one object."
        func prompt(markerOnlySystem: Bool, reasoning: [String: Any]) async throws -> String {
            var assistant: [String: Any] = ["role": "assistant", "content": Self.austin]
            assistant.merge(reasoning) { _, added in added }
            var messages: [[String: Any]] = [
                ["role": "user", "content": "Weather in Austin as JSON."], assistant,
                ["role": "user", "content": "Again, as one JSON object."],
            ]
            if markerOnlySystem {
                messages.insert(["role": "system",
                    "content": "\n\n<total_tokens>9 tokens left</total_tokens>"], at: 0)
            }
            var body = Self.jsonObjectBody()
            body["messages"] = messages
            let prompts = PromptCapture()
            let served = try await serve(body, output: ["Done.</think>", Self.austin], prompts: prompts)
            #expect(served.error == nil && served.content == Self.austin)
            return try #require(prompts.prompts.first)
        }
        let expected = try await prompt(
            markerOnlySystem: false, reasoning: ["reasoning_content": thought])
        for returned: [String: Any] in [
            ["reasoning": thought],
            ["reasoning_details": [["type": "reasoning.text", "text": thought]]],
        ] {
            let marked = try await prompt(markerOnlySystem: true, reasoning: returned)
            #expect(marked == expected)
            #expect(marked.contains("<think>\(thought)</think>"))
            #expect(marked.contains("<|system|>You must respond with a single valid JSON object."))
            #expect(!marked.contains("<total_tokens>"))
        }
    }

    /// Nothing unvalidated reaches the client: prose, a schema violation or a
    /// truncated value is a typed 422 after the streamed reasoning, with no
    /// content frame. Errors never quote output.
    @Test(arguments: [
        (["PRIVATE: it is sunny in Austin."], CBv2FinishReason.stop, "json_object"),
        (["[\"PRIVATE\"]"], .stop, "json_object"),
        ([#"{"city":"PRIVATE","temperature_f":75,"conditions":"hot"}"#], .stop, "json_schema"),
        ([#"{"city":"PRIVATE","temperature_f":75.5,"conditions":"sunny"}"#], .stop, "json_schema"),
        ([#"{"city":"PRIVATE","temperature_f":75,"conditions":"sunny","extra":1}"#], .stop, "json_schema"),
        ([#"{"city":"PRIVATE","temp"#], .stop, "json_object"),
    ])
    func invalidJSONAnswerIsATyped422WithNoContent(
        output: [String], finish: CBv2FinishReason, format: String
    ) async throws {
        var body = format == "json_object" ? Self.jsonObjectBody() : Self.jsonSchemaBody()
        body["reasoning"] = ["enabled": false]
        let served = try await serve(body, output: output, finish: finish)
        #expect(served.content.isEmpty && served.finishReason == nil)
        let error = try #require(served.error as? MLXOpenAIServiceError)
        guard case .invalidResponseFormatOutput(let message) = error else {
            Issue.record("unexpected \(error)"); return
        }
        #expect(!message.contains("PRIVATE"))
        #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 422)
    }

    /// The budget, not the model, ended these (`TokenLimitCutPolicy`): the
    /// withheld answer leaves as generated and the stream ends `length`, also
    /// when the whole budget went to reasoning.
    @Test(arguments: [
        ([#"{"city":"Austin","temp"#], "json_object"),
        (["reasoning that never ends"], "json_schema"),
    ])
    func answerCutAtTheLimitEndsAsLength(output: [String], format: String) async throws {
        var body = format == "json_object" ? Self.jsonObjectBody() : Self.jsonSchemaBody()
        body["reasoning"] = ["enabled": false]
        let served = try await serve(body, output: output, finish: .length)
        #expect(served.error == nil && served.finishReason == "length", "\(String(describing: served.error))")
        if format == "json_object" { #expect(served.content == output.joined()) }
    }

    // MARK: - reasoning-content-return

    /// OpenRouter's current `reasoning-content-return` prompt. Its earlier
    /// `get_time` call returns reasoning that holds the secret word, so the
    /// answer can repeat it only when the returned reasoning renders.
    static let secretWordPrompt = "Call the get_time tool. While thinking, choose a secret word. After the tool returns, reply with exactly \"SECRET: <word>\" using the secret word from your thinking. If you cannot see your earlier thinking, reply \"SECRET: unknown\"."
    static let secretWordThought = "I must call get_time first. My secret word is zephyr."

    /// The secret-word turn with the reasoning returned in `carrier`
    /// (`reasoning`, Darkbloom's streamed `reasoning_details` entry, or both).
    /// `strict` declares `get_time` in OpenAI's strict form and returns the
    /// call's arguments as `""`; otherwise as `{}`.
    static func secretWordBody(carrier: String, strict: Bool, controls: String) throws -> [String: Any] {
        let detail: [String: Any] = [
            "type": "reasoning.text", "text": secretWordThought, "id": "reasoning-text-0", "format": "unknown",
            "index": 0, "signature": NSNull(),
        ]
        var assistant: [String: Any] = [
            "role": "assistant", "content": NSNull(),
            "tool_calls": [["id": "call_get_time", "type": "function", "index": 0,
                            "function": ["name": "get_time", "arguments": strict ? "" : "{}"]]],
        ]
        if carrier != "reasoning_details" { assistant["reasoning"] = secretWordThought }
        if carrier != "reasoning" { assistant["reasoning_details"] = [detail] }
        var function: [String: Any] = ["name": "get_time", "description": "Get the current time",
            "parameters": ["type": "object", "properties": [String: Any]()]]
        if strict {
            function["parameters"] = ["type": "object", "properties": [String: Any](), "required": [String](),
                                      "additionalProperties": false]
            function["strict"] = true
        }
        var body: [String: Any] = [
            "model": model, "stream": true, "stream_options": ["include_usage": true],
            "messages": [
                ["role": "user", "content": secretWordPrompt], assistant,
                ["role": "tool", "tool_call_id": "call_get_time", "content": "2026-10-24T05:12:00Z"],
            ],
            "tools": [["type": "function", "function": function]],
        ]
        let merged = try #require(JSONSerialization.jsonObject(with: Data(controls.utf8)) as? [String: Any])
        body.merge(merged) { _, added in added }
        return body
    }

    /// The secret-word form of `reasoning-content-return` with each reasoning
    /// carrier, the OpenAI strict declaration and empty-string arguments, and
    /// OpenRouter's reasoning controls, `reasoning.context` and
    /// `reasoning.mode` included (both refused with 400 before). The returned
    /// reasoning renders in the call's thinking block and the answer is served.
    @Test(arguments: [
        ("reasoning", false, "{}"),
        ("reasoning_details", true, #"{"reasoning":{"enabled":true}}"#),
        ("both", true, #"{"reasoning":{"effort":"high"},"tool_choice":"auto","parallel_tool_calls":true}"#),
        ("reasoning_details", false, #"{"reasoning":{"max_tokens":2048,"exclude":false},"include_reasoning":true}"#),
        ("both", true, #"{"reasoning":{"enabled":true,"context":"all_turns"}}"#),
        ("reasoning", true, #"{"reasoning":{"effort":"medium","context":"current_turn","mode":"standard"}}"#),
    ])
    func openRouterSecretWordReasoningReturnIsServed(carrier: String, strict: Bool, controls: String) async throws {
        let prompts = PromptCapture()
        let served = try await serve(
            Self.secretWordBody(carrier: carrier, strict: strict, controls: controls),
            output: ["The tool returned the time; my word was zephyr.", "</think>", "SECRET: zephyr"],
            prompts: prompts)
        #expect(served.error == nil)
        #expect(served.reasoning == "The tool returned the time; my word was zephyr.")
        #expect(served.content == "SECRET: zephyr" && served.finishReason == "stop")
        let prompt = try #require(prompts.prompts.first)
        #expect(prompt.contains(
            "<|assistant|><think>\(Self.secretWordThought)</think><tool_call>get_time</tool_call><|observation|>"))
        #expect(prompt.hasSuffix("<tool_response>2026-10-24T05:12:00Z</tool_response><|assistant|><think>"))
    }

    // MARK: - Forced tool_choice

    /// OpenRouter's captured `orIncidentAuto` request, byte for byte as the
    /// platform conformance fixture holds it (`coordinator/tests/internal/
    /// conformance/incident_fixtures.go`): its `strict` weather tool with
    /// thinking off. The capability tests replace only `tool_choice`.
    static let capturedOpenRouterToolAuto = #"{"messages":[{"content":"What is the weather like in Boston, MA in fahrenheit?","role":"user"}],"reasoning":{"enabled":false},"stream":true,"tool_choice":"auto","tools":[{"function":{"description":"Get the current weather in a given location","name":"get_current_weather","parameters":{"additionalProperties":false,"properties":{"location":{"description":"The city and state, e.g. San Francisco, CA","type":"string"},"unit":{"enum":["celsius","fahrenheit"],"type":"string"}},"required":["location","unit"],"type":"object"},"strict":true},"type":"function"}]}"#
    static let weatherCall = "<tool_call>get_current_weather<arg_key>location</arg_key><arg_value>Boston, MA</arg_value><arg_key>unit</arg_key><arg_value>fahrenheit</arg_value></tool_call>"
    static var requiredChoice: Any { "required" }
    static var namedChoice: Any { ["type": "function", "function": ["name": "get_current_weather"]] }

    static func forcedToolBody(_ choice: Any, replacing fields: [String: Any] = [:]) throws -> [String: Any] {
        var body = try #require(JSONSerialization.jsonObject(
            with: Data(capturedOpenRouterToolAuto.utf8)) as? [String: Any])
        body["model"] = model
        body["tool_choice"] = choice
        body.merge(fields) { _, replacement in replacement }
        return body
    }

    /// OpenRouter's `tool-choice-required` and `tool-choice-function`. The
    /// coordinator refused both (no GLM provider advertised the tool-constraint
    /// protocol) and the provider refused them in its prompt policy. Now the
    /// forcing instruction renders, the call is withheld until it parses and
    /// validates, and it is exposed as one OpenAI tool call.
    @Test(arguments: ["required", "named"])
    func openRouterForcedToolChoiceIsServedWithAValidatedCall(choice: String) async throws {
        let body = try Self.forcedToolBody(choice == "required" ? Self.requiredChoice : Self.namedChoice)
        let prompts = PromptCapture()
        let served = try await serve(body, output: ["\n", Self.weatherCall], prompts: prompts)
        #expect(served.error == nil && served.content.isEmpty && served.reasoning.isEmpty)
        #expect(served.toolCalls.count == 1 && served.toolCalls.first?.name == "get_current_weather")
        let arguments = try #require(try JSONSerialization.jsonObject(
            with: Data((served.toolCalls.first?.arguments ?? "").utf8)) as? [String: String])
        #expect(arguments == ["location": "Boston, MA", "unit": "fahrenheit"])
        #expect(served.finishReason == "tool_calls")
        // No sampler constraint or logprobs: GLM's native engine admits it.
        #expect(served.nativeRefusals == [nil])
        let prompt = try #require(prompts.prompts.first)
        #expect(prompt.contains("<tools>\n{\"description\": \"Get the current weather in a given location\", \"name\": \"get_current_weather\""))
        #expect(prompt.contains(choice == "required"
            ? "Call the declared function 'get_current_weather' now." : "even when another function seems more relevant"))
        #expect(prompt.hasSuffix("fahrenheit?\n\nCall the declared function 'get_current_weather' now. You must emit one or more 'get_current_weather' tool calls with valid arguments before any final answer, "
            + (choice == "required" ? "even when the user's request does not require the tool. " : "even when another function seems more relevant. ")
            + "Include all independent calls to 'get_current_weather' requested by the user in this response. Do not stop after the first call or wait for results between independent calls. "
            + "Your entire response must consist of " + (choice == "required" ? "tool calls" : "'get_current_weather' tool calls")
            + "; a text answer is forbidden. For any required string argument without an obvious value, use the user's request text.<|assistant|><think>"))
        #expect(served.firstWithheldOutputAt != nil)
    }

    /// With thinking on, reasoning streams first and the withheld call follows.
    /// A named choice offers only the selected function.
    @Test func forcedCallAfterReasoningStreamsTheReasoningFirst() async throws {
        var body = try Self.forcedToolBody(Self.namedChoice, replacing: ["reasoning": ["enabled": true]])
        var tools = try #require(body["tools"] as? [[String: Any]])
        tools.append(["type": "function", "function": ["name": "get_forecast",
            "parameters": ["type": "object", "properties": ["city": ["type": "string"]]]] as [String: Any]])
        body["tools"] = tools
        let prompts = PromptCapture()
        let served = try await serve(body, output: [
            "Boston weather needs the tool", " in fahrenheit.</think>", Self.weatherCall,
        ], prompts: prompts)
        #expect(served.error == nil)
        #expect(served.reasoning == "Boston weather needs the tool in fahrenheit.")
        #expect(served.order.first == "reasoning" && served.order.last == "tool" && served.content.isEmpty)
        #expect(served.toolCalls.map(\.name) == ["get_current_weather"])
        #expect(served.nativeRefusals == [nil])
        let prompt = try #require(prompts.prompts.first)
        #expect(!prompt.contains("get_forecast"))
    }

    /// Control for the native-engine evidence above: GLM's engine captures
    /// logprobs (`EngineV2.acceptsLogprobRows`), so it admits a logprobs row,
    /// and the same check refuses that row for a native engine that cannot
    /// capture them (MiMo), so the evidence is not vacuous.
    @Test func nativeEngineEvidenceAdmitsGLMLogprobsButRefusesNonCapturingEngines() async throws {
        var body = Self.jsonObjectBody()
        body.removeValue(forKey: "response_format")
        // The coordinator handler threads the sealed body's logprobs request
        // this way (`ProviderLoop+InferenceHandler`).
        let served = try await serve(body, output: ["Sunny."], logprobs: EngineV2LogprobsPlumbing(topLogprobs: 2))
        #expect(served.nativeRefusals == [nil])
        let refusal = try #require(served.nonCapturingNativeRefusals.first ?? nil)
        #expect(refusal.hasPrefix(EngineV2Translation.unsupportedOutputControlPrefix))
    }

    /// Prose, a missing call, the wrong function, a schema violation, an
    /// unterminated frame or a call with trailing text is a typed 422. To a
    /// client that does not stream (the call is withheld), nothing is exposed.
    @Test(arguments: [
        ("required", ["PRIVATE: it is 72F in Boston."], CBv2FinishReason.stop),
        ("required", ["PRIVATE " + weatherCall], .stop),
        ("required", [weatherCall.replacingOccurrences(of: "fahrenheit", with: "kelvin")], .stop),
        ("named", ["<tool_call>get_forecast<arg_key>city</arg_key><arg_value>PRIVATE</arg_value></tool_call>"], .stop),
        ("named", [String(weatherCall.prefix(60))], .stop),
        ("named", [weatherCall + "PRIVATE trailing"], .stop),
    ])
    func noncompliantForcedOutputIsATyped422WithNothingExposed(
        choice: String, output: [String], finish: CBv2FinishReason
    ) async throws {
        let body = try Self.forcedToolBody(choice == "required" ? Self.requiredChoice : Self.namedChoice,
            replacing: ["stream": false])
        let served = try await serve(body, output: output, finish: finish)
        #expect(served.toolCalls.isEmpty && served.content.isEmpty && served.finishReason == nil)
        let error = try #require(served.error as? MultiModelBatchSchedulerEngineError)
        guard case .toolChoiceViolation(let message) = error else {
            Issue.record("unexpected \(error)"); return
        }
        #expect(!message.contains("PRIVATE"))
        #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 422)
    }

    /// `text` as the model generates it: one delta per frame tag and value.
    static func tagPieces(_ text: String) -> [String] {
        var pieces: [String] = []
        for character in text {
            if character == "<" || pieces.isEmpty || pieces[pieces.count - 1].hasSuffix(">") {
                pieces.append("")
            }
            pieces[pieces.count - 1].append(character)
        }
        return pieces
    }

    /// The guard withholds the forced call through validation. Under rollback
    /// a late refusal can follow a fragment; `started` describes that path.
    @Test(arguments: [
        ("required", ["PRIVATE: it is 72F in Boston."], ToolNoncomplianceCheck.forcedChoice, false),
        ("required", ["PRIVATE " + weatherCall], .forcedChoice, false),
        ("required", [weatherCall.replacingOccurrences(of: "fahrenheit", with: "kelvin")], .schema, false),
        ("required", tagPieces(weatherCall.replacingOccurrences(of: "fahrenheit", with: "kelvin")), .schema, true),
        ("named", tagPieces("<tool_call>get_forecast<arg_key>city</arg_key><arg_value>PRIVATE</arg_value></tool_call>"),
            .nativeOutput, false),
        ("named", tagPieces(String(weatherCall.prefix(60))), .unterminated, true),
        ("named", tagPieces(weatherCall) + ["PRIVATE trailing"], .forcedChoice, true),
    ])
    func noncompliantForcedOutputToAStreamingClientIsRefusedInBand(
        choice: String, output: [String], check: ToolNoncomplianceCheck, started: Bool
    ) async throws {
        let forced = choice == "required" ? Self.requiredChoice : Self.namedChoice
        let guarded = try await serve(try Self.forcedToolBody(forced, replacing: ["stream": true]), output: output)
        #expect(guarded.content.isEmpty && guarded.finishReason == nil && guarded.toolCalls.isEmpty)
        #expect(!guarded.order.contains("tool"))
        let refusal = try #require(guarded.error)
        #expect(ProviderLoop.mapInferenceErrorToStatus(refusal) == 422)
        #expect(!String(describing: refusal).contains("PRIVATE"))
        let expectedCheck: ToolNoncomplianceCheck = choice == "named" ? .nativeOutput : check
        #expect(classifyToolNoncomplianceCheck(refusal) == expectedCheck)
        // Rollback still exercises late failures after partial exposure.
        let served = try await ToolCallSchemaGuard.$enabled.withValue(false) {
            try await serve(try Self.forcedToolBody(forced, replacing: ["stream": true]), output: output)
        }
        #expect(served.content.isEmpty && served.finishReason == nil)
        #expect(served.toolCalls.map(\.name) == (started ? ["get_current_weather"] : []))
        #expect(!served.toolCalls.contains { $0.arguments.contains("PRIVATE") })
        let error = try #require(served.error as? MultiModelBatchSchedulerEngineError)
        guard case .toolChoiceViolation(let message) = error else {
            Issue.record("unexpected \(error)"); return
        }
        #expect(!message.contains("PRIVATE"))
        #expect(classifyToolNoncomplianceCheck(error) == check, "\(message)")
        #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 422)
        guard !started else { return }
        let withheld = try await serve(try Self.forcedToolBody(forced, replacing: ["stream": false]), output: output)
        #expect(withheld.error.flatMap(classifyToolNoncomplianceCheck) == check)
    }

    /// A forced call the budget cut is the limit's, not the model's
    /// (`TokenLimitCutPolicy`), and the stream ends `length`. Withheld (a
    /// client that does not stream), its frame is dropped and nothing is
    /// exposed; streamed, its name and the fragments that left stay open.
    @Test(arguments: ["required", "named"], [false, true])
    func forcedCallCutAtTheLimitEndsAsLength(choice: String, clientStreams: Bool) async throws {
        let body = try Self.forcedToolBody(choice == "required" ? Self.requiredChoice : Self.namedChoice,
            replacing: ["stream": clientStreams])
        let served = try await serve(body, output: [String(Self.weatherCall.prefix(60))], finish: .length)
        #expect(served.error == nil && served.finishReason == "length", "\(String(describing: served.error))")
        Self.expectCutCall(served, clientStreams: false)
        #expect(!served.order.contains("tool"))
        let rollback = try await ToolCallSchemaGuard.$enabled.withValue(false) {
            try await serve(body, output: [String(Self.weatherCall.prefix(60))], finish: .length)
        }
        #expect(rollback.error == nil && rollback.finishReason == "length")
        Self.expectCutCall(rollback, clientStreams: clientStreams)
    }

    /// An `auto` call frame the budget cut is never published as text:
    /// withheld it is dropped, streamed it stays open.
    @Test(arguments: [false, true])
    func autoCallCutAtTheLimitEndsAsLength(clientStreams: Bool) async throws {
        let served = try await serve(try Self.forcedToolBody("auto", replacing: ["stream": clientStreams]),
            output: [String(Self.weatherCall.prefix(60))], finish: .length)
        #expect(served.error == nil && served.finishReason == "length", "\(String(describing: served.error))")
        Self.expectCutCall(served, clientStreams: false)
        #expect(!served.order.contains("tool"))
        let rollback = try await ToolCallSchemaGuard.$enabled.withValue(false) {
            try await serve(try Self.forcedToolBody("auto", replacing: ["stream": clientStreams]),
                output: [String(Self.weatherCall.prefix(60))], finish: .length)
        }
        #expect(rollback.error == nil && rollback.finishReason == "length")
        Self.expectCutCall(rollback, clientStreams: clientStreams)
    }

    private static func expectCutCall(_ served: ServedResponse, clientStreams: Bool) {
        #expect(served.content.isEmpty)
        if clientStreams {
            #expect(served.toolCalls.map(\.name) == ["get_current_weather"])
            let arguments = served.toolCalls.first?.arguments ?? ""
            #expect((try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) == nil, "left open: \(arguments)")
        } else {
            #expect(served.toolCalls.isEmpty)
        }
    }

    /// After reasoning starts the guard drops the invalid auto call for both
    /// clients. Under rollback the client's stream setting decides exposure.
    @Test(arguments: [true, false])
    func strictCallAfterReasoningFollowsTheClientsStream(clientStreams: Bool) async throws {
        let body = try Self.forcedToolBody("auto", replacing: ["reasoning": ["enabled": true], "stream": clientStreams])
        let kelvin = Self.weatherCall.replacingOccurrences(of: "fahrenheit", with: "kelvin")
        let guarded = try await serve(body, output: ["Checking.", "</think>", kelvin])
        #expect(guarded.reasoning == "Checking." && guarded.content.isEmpty)
        #expect(guarded.error == nil && guarded.finishReason == "stop")
        #expect(guarded.toolCalls.isEmpty && !guarded.order.contains("tool"))
        let served = try await ToolCallSchemaGuard.$enabled.withValue(false) {
            try await serve(body, output: ["Checking.", "</think>", kelvin])
        }
        #expect(served.reasoning == "Checking.")
        if clientStreams {
            #expect(served.error == nil && served.finishReason == "tool_calls", "\(String(describing: served.error))")
            #expect(served.toolCalls.map(\.name) == ["get_current_weather"])
        } else {
            #expect(served.toolCalls.isEmpty && served.finishReason == nil)
            #expect(classifyToolNoncomplianceCheck(try #require(served.error)) == .schema)
        }
    }

    /// The coordinator routes required/named GLM requests only to providers
    /// that list the concrete model under tool-constraint protocol v1.
    @Test func providerAdvertisesForcedToolChoiceForTheGLMServingIdentity() throws {
        func model(_ id: String, _ type: String?) -> ModelInfo {
            ModelInfo(id: id, modelType: type, sizeBytes: 1, estimatedMemoryGb: 1)
        }
        let models = [model(Self.model, "glm5_next"), model(GLM5NextLocalQualification.modelID, "glm5_next"),
                      model("glm-5.3-flash-unqualified", "glm5_next"), model(Self.model, "llama")]
        let bytes = try CoordinatorClientCodec.encodeOutboundMessage(.modelsUpdate(models: models))
        guard case .modelsUpdate(let update) = try ProviderProtocolCodec.decodeProviderMessage(from: bytes) else {
            Issue.record("expected models_update"); return
        }
        #expect(update.toolConstraintProtocol == 1)
        #expect(update.toolConstraintModels == [GLM5NextLocalQualification.modelID, Self.model].sorted())
    }

    /// The service validates assistant text even beside a call. A call alone
    /// needs no JSON answer; its arguments follow the tool declaration.
    @Test(arguments: ["auto", "required"])
    func jsonFormatWithToolsServesAValidatedAnswerOrACall(choice: String) async throws {
        let body = try Self.forcedToolBody(choice == "auto" ? "auto" : Self.requiredChoice,
            replacing: ["response_format": ["type": "json_object"]])
        let prompts = PromptCapture()
        let preamble = choice == "auto" ? #"{"checking":"Boston"}"# : "\n"
        let called = try await serve(body, output: [preamble, Self.weatherCall], prompts: prompts)
        #expect(called.error == nil && called.content == (choice == "auto" ? preamble : ""))
        #expect(called.toolCalls.map(\.name) == ["get_current_weather"] && called.finishReason == "tool_calls")
        let arguments = try #require(try JSONSerialization.jsonObject(
            with: Data((called.toolCalls.first?.arguments ?? "").utf8)) as? [String: String])
        #expect(arguments == ["location": "Boston, MA", "unit": "fahrenheit"])
        #expect(called.nativeRefusals == [nil])
        let prompt = try #require(prompts.prompts.first)
        #expect(prompt.contains("<|system|>You must respond with a single valid JSON object."))
        #expect(prompt.contains("\"name\": \"get_current_weather\""))
        guard choice == "auto" else { return }
        let mixed = try await serve(body, output: ["Checking Boston.\n", Self.weatherCall])
        #expect(mixed.toolCalls.map(\.name) == ["get_current_weather"] && mixed.finishReason == nil)
        let mixedError = try #require(mixed.error as? MLXOpenAIServiceError)
        guard case .invalidResponseFormatOutput = mixedError else {
            Issue.record("unexpected \(mixedError)"); return
        }
        let answered = try await serve(body, output: ["\n", "```json\n" + Self.austin + "\n```"])
        #expect(answered.error == nil && answered.toolCalls.isEmpty)
        #expect(answered.content == Self.austin && answered.order == ["content"] && answered.finishReason == "stop")
        let prose = try await serve(body, output: ["PRIVATE: it is sunny in Austin."])
        #expect(prose.content.isEmpty && prose.finishReason == nil)
        let error = try #require(prose.error as? MLXOpenAIServiceError)
        #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 422)
    }

    /// SSE frames with the per-response `id` and `created` fixed.
    static func stableFrames(_ frames: [String]) -> [String] {
        frames.map {
            $0.replacingOccurrences(of: #""id":"[^"]*""#, with: #""id":"ID""#, options: .regularExpression)
                .replacingOccurrences(of: #""created":[0-9]+"#, with: #""created":0"#, options: .regularExpression)
        }
    }

    /// Without a JSON format, GLM tool requests to a client that does not
    /// stream send the frames they sent before a JSON format could sit beside
    /// tools, byte for byte and in order; neither the format's answer terminal
    /// nor streamed calls add anything to them.
    @Test func toolRequestsWithoutAJSONFormatKeepTheirFrames() async throws {
        let chunk = #""created":0,"id":"ID","model":"glm-5.3-flash","object":"chat.completion.chunk""#
        let role = #"data: {"choices":[{"delta":{"role":"assistant"},"index":0}],"# + chunk + "}"
        let preamble = #"data: {"choices":[{"delta":{"content":"Checking Boston.\n"},"index":0}],"# + chunk + "}"
        let call = #"data: {"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"{\"location\":\"Boston, MA\",\"unit\":\"fahrenheit\"}","name":"get_current_weather"},"id":"ID","index":0,"type":"function"}]},"index":0}],"#
            + chunk + "}"
        let finish = #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls","index":0}],"# + chunk + "}"
        for (choice, output, frames) in [
            ("auto" as Any, ["Checking Boston.\n", Self.weatherCall], [role, preamble, call, finish, "data: [DONE]"]),
            (Self.requiredChoice, ["\n", Self.weatherCall], [role, call, finish, "data: [DONE]"]),
        ] {
            let served = try await serve(try Self.forcedToolBody(choice, replacing: ["stream": false]), output: output)
            #expect(served.error == nil)
            #expect(Self.stableFrames(served.frames) == frames.map { $0 + "\n\n" })
        }
    }

    /// To a client that streams, the same call leaves as its header (the
    /// name, empty arguments), then argument fragments as they become
    /// certain; the text, the finish and the rebuilt call are the same.
    @Test func streamedToolRequestsSendTheCallInFragments() async throws {
        let chunk = #""created":0,"id":"ID","model":"glm-5.3-flash","object":"chat.completion.chunk""#
        let role = #"data: {"choices":[{"delta":{"role":"assistant"},"index":0}],"# + chunk + "}"
        let preamble = #"data: {"choices":[{"delta":{"content":"Checking Boston.\n"},"index":0}],"# + chunk + "}"
        let header = #"data: {"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"","name":"get_current_weather"},"id":"ID","index":0,"type":"function"}]},"index":0}],"#
            + chunk + "}"
        let fragments = [#"{\"location\":\""#, #"Boston, MA\""#, #",\"unit\":\""#, #"fahrenheit\""#, "}"].map {
            #"data: {"choices":[{"delta":{"tool_calls":[{"function":{"arguments":""# + $0
                + #""},"index":0}]},"index":0}],"# + chunk + "}"
        }
        let finish = #"data: {"choices":[{"delta":{},"finish_reason":"tool_calls","index":0}],"# + chunk + "}"
        for (choice, output, frames) in [
            ("auto" as Any, ["Checking Boston.\n", Self.weatherCall],
             [role, preamble, header] + fragments + [finish, "data: [DONE]"]),
            (Self.requiredChoice, ["\n", Self.weatherCall], [role, header] + fragments + [finish, "data: [DONE]"]),
        ] {
            let guarded = try await serve(try Self.forcedToolBody(choice, replacing: ["stream": true]), output: output)
            let whole = try await serve(try Self.forcedToolBody(choice, replacing: ["stream": false]), output: output)
            #expect(guarded.error == nil && guarded.finishReason == "tool_calls")
            #expect(guarded.order.filter { $0 == "tool" }.count == 1)
            #expect(Self.stableFrames(guarded.frames) == Self.stableFrames(whole.frames))
            let served = try await ToolCallSchemaGuard.$enabled.withValue(false) {
                try await serve(try Self.forcedToolBody(choice, replacing: ["stream": true]), output: output)
            }
            #expect(served.error == nil)
            #expect(Self.stableFrames(served.frames) == frames.map { $0 + "\n\n" })
            let arguments = try #require(try JSONSerialization.jsonObject(
                with: Data((served.toolCalls.first?.arguments ?? "").utf8)) as? [String: String])
            #expect(arguments == ["location": "Boston, MA", "unit": "fahrenheit"])
        }
    }

    // Structured-output schemas as pydantic, zod and OpenAI strict mode emit
    // them, with keywords outside the subset Flint compiles into a grammar.
    static let pydanticReport = ##"{"$defs":{"Day":{"properties":{"day":{"title":"Day","type":"string"},"high_f":{"title":"High F","type":"integer"}},"required":["day","high_f"],"title":"Day","type":"object"}},"properties":{"city":{"title":"City","type":"string"},"note":{"anyOf":[{"type":"string"},{"type":"null"}],"default":null,"title":"Note"},"days":{"items":{"$ref":"#/$defs/Day"},"title":"Days","type":"array"}},"required":["city","days"],"title":"Report","type":"object"}"##
    static let zodPage = #"{"$schema":"http://json-schema.org/draft-07/schema#","type":"object","additionalProperties":false,"properties":{"url":{"type":"string","format":"uri"},"count":{"type":"integer","minimum":0},"tags":{"type":"array","items":{"type":"string"},"maxItems":50}},"required":["url","count","tags"]}"#
    static let strictNullable = #"{"type":"object","additionalProperties":false,"required":["answer","note"],"properties":{"answer":{"type":"string"},"note":{"type":["string","null"]}}}"#
    static let prefixedID = #"{"type":"object","properties":{"id":{"type":"string","pattern":"^ord_"}},"required":["id"]}"#
    static let untypedLeaf = #"{"type":"object","properties":{"value":{"description":"any JSON value"}},"required":["value"]}"#

    static func structuredOutputBody(_ schema: String) throws -> [String: Any] {
        var body = jsonSchemaBody()
        body["reasoning"] = ["enabled": false]
        body["response_format"] = ["type": "json_schema", "json_schema": [
            "name": "report", "strict": true, "schema": try JSONSerialization.jsonObject(with: Data(schema.utf8)),
        ] as [String: Any]]
        return body
    }

    /// GLM compiles no grammar, so these schemas are served as on the other
    /// families, steered by the caller's schema, and a conforming answer is
    /// exposed. They were refused with 400 before generation.
    @Test(arguments: [
        (pydanticReport, #"{"city":"Austin","note":null,"days":[{"day":"Mon","high_f":75}]}"#),
        (zodPage, #"{"url":"https://a.example","count":3,"tags":["x"]}"#),
        (strictNullable, #"{"answer":"ok","note":null}"#),
        (prefixedID, #"{"id":"ord_42"}"#),
        (untypedLeaf, #"{"value":[1,{"a":true}]}"#),
    ])
    func structuredOutputSchemaIsServed(schema: String, answer: String) async throws {
        let prompts = PromptCapture()
        let served = try await serve(try Self.structuredOutputBody(schema), output: ["\n", answer], prompts: prompts)
        #expect(served.error == nil)
        #expect(served.content == answer && served.finishReason == "stop")
        #expect(served.nativeRefusals == [nil])
        #expect(try #require(prompts.prompts.first).contains("JSON Schema:"))
    }

    /// The answer is validated against the caller's schema, including
    /// keywords the subset lacks: a violation is the typed 422 with no content.
    @Test(arguments: [
        (pydanticReport, #"{"city":"PRIVATE","note":3,"days":[]}"#),
        (zodPage, #"{"url":"https://a.example","count":-1,"tags":[]}"#),
        (zodPage, #"{"url":"https://a.example","count":1,"tags":[],"PRIVATE":true}"#),
        (zodPage, #"{"url":"https://a.example","tags":["PRIVATE"]}"#),
        (strictNullable, #"{"answer":"PRIVATE","note":false}"#),
        (prefixedID, #"{"id":"PRIVATE"}"#),
    ])
    func structuredOutputSchemaViolationIsATyped422(schema: String, answer: String) async throws {
        let served = try await serve(try Self.structuredOutputBody(schema), output: [answer])
        #expect(served.content.isEmpty && served.finishReason == nil)
        let error = try #require(served.error as? MLXOpenAIServiceError)
        guard case .invalidResponseFormatOutput(let message) = error else {
            Issue.record("unexpected \(error)"); return
        }
        #expect(!message.contains("PRIVATE"))
        #expect(ProviderLoop.mapInferenceErrorToStatus(error) == 422)
    }
}
