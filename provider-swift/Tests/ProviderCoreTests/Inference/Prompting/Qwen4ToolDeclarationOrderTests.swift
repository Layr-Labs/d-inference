// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B renders tool declarations in the member order the request
/// sent (`TemplateJSONOrder`), as Qwen's encoder does, and never in a Swift
/// dictionary's order: that order differs between dictionary instances (each
/// storage seeds its own hashing) and between processes, so the same request
/// would get different prompts and prefix-cache keys.
@Suite("Qwen4 tool declaration order")
struct Qwen4ToolDeclarationOrderTests {
    static let modelType = "qwen4_moe"

    struct Fixture {
        let body: Data
        let text: String
        let ids: [Int]
    }

    /// `Fixtures/Qwen4MoE/tool_order_parallel.json`: a request's own bytes and
    /// the official render of it.
    static func fixture() throws -> Fixture {
        let url = try #require(Bundle.module.url(
            forResource: "tool_order_parallel", withExtension: "json", subdirectory: "Fixtures/Qwen4MoE"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return Fixture(body: Data(try #require(object["body_json"] as? String).utf8),
                       text: try #require(object["text"] as? String),
                       ids: try #require(object["ids"] as? [Int]))
    }

    /// The native encoder's segments, one "token" each.
    final class Recorder: Qwen4SegmentTokenizer, @unchecked Sendable {
        var segments: [String] = []
        func encodeSegment(_ text: String, allowSpecial: Bool) -> [Int] {
            segments.append(text)
            return [segments.count]
        }
        var text: String { segments.joined() }
    }

    static func encoded(_ input: ProviderPromptContractPipeline.NormalizedInput) throws -> String {
        let recorder = Recorder()
        _ = try Qwen4NativeChatEncoding.tokens(messages: input.messages, tools: input.tools,
            additionalContext: input.additionalContext, tokenizer: recorder)
        return recorder.text
    }

    /// The request as the coordinator route (`decodeInboundChatRequest`) or
    /// the local API (`decodeOpenAIRequest`, `extractChatTemplateControls`)
    /// decodes it.
    static func decoded(_ body: Data, coordinator: Bool) throws
        -> (request: OpenAIChatCompletionRequest, controls: ChatTemplateControls) {
        if coordinator {
            let inbound = try ProviderLoop.decodeInboundChatRequest(body)
            return (inbound.request, inbound.extensions.templateControls.resolvingPromptDate())
        }
        return (try ProviderLoop.decodeOpenAIRequest(body, modelType: modelType),
                ProviderLoop.extractChatTemplateControls(from: body).resolvingPromptDate())
    }

    /// Both served decodes read the declarations as sent, and the prompt is the
    /// official render, byte for byte.
    @Test(arguments: [true, false])
    func theServedPathRendersTheRequestsOwnOrder(coordinator: Bool) throws {
        let fixture = try Self.fixture()
        let (request, controls) = try Self.decoded(fixture.body, coordinator: coordinator)
        #expect(controls.templateJSON.declarations?.count == 2)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: Self.modelType)
        let input = try ProviderPromptContractPipeline.templateInput(
            prepared: prepared, request: request, modelType: Self.modelType, templateControls: controls)
        #expect(try Self.encoded(input) == fixture.text)
    }

    /// `value` with every object rebuilt as a new dictionary of at least
    /// `capacity` buckets, its keys inserted rotated by `rotation`: the same
    /// content in another storage, so another iteration order.
    static func relaid(_ value: any Sendable, capacity: Int, rotation: Int) -> any Sendable {
        if let object = value as? [String: any Sendable] {
            let keys = object.keys.sorted()
            var copy = [String: any Sendable](minimumCapacity: capacity)
            for index in keys.indices {
                let key = keys[(index + rotation) % keys.count]
                copy[key] = relaid(object[key]!, capacity: capacity, rotation: rotation)
            }
            return copy
        }
        if let items = value as? [any Sendable] {
            return items.map { relaid($0, capacity: capacity, rotation: rotation) }
        }
        return value
    }

    /// The prompt pipeline hands the encoder the same declarations in
    /// dictionaries that iterate in different orders. With the body's
    /// declarations read they render in the request's order; without them
    /// (`Evidence()`: a path that did not read the body) sorted by key.
    /// Either way every layout gives the same prompt.
    @Test func noLayoutOfTheDeclarationsChangesThePrompt() throws {
        let fixture = try Self.fixture()
        let (request, controls) = try Self.decoded(fixture.body, coordinator: true)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: Self.modelType)
        let input = try ProviderPromptContractPipeline.normalizedInput(
            prepared: prepared, request: request, modelType: Self.modelType, templateControls: controls)
        let tools = try #require(input.tools)
        let layouts = (0..<24).map { index in
            tools.map { Self.relaid($0, capacity: index * 3, rotation: index) as! [String: any Sendable] }
        }
        // The layouts do iterate differently.
        let orders = Set(layouts.map { layout -> [String] in
            let function = layout[1]["function"] as! [String: any Sendable]
            let parameters = function["parameters"] as! [String: any Sendable]
            return Array(function.keys) + Array((parameters["properties"] as! [String: any Sendable]).keys)
        })
        #expect(orders.count > 1)

        func prompt(_ tools: [[String: any Sendable]], _ evidence: TemplateJSONOrder.Evidence) throws -> String {
            let ordered = TemplateJSONOrder.apply(messages: input.messages, tools: tools,
                additionalContext: input.additionalContext, request: request, evidence: evidence,
                modelType: Self.modelType)
            return try Self.encoded(.init(messages: ordered.messages, tools: ordered.tools,
                                          additionalContext: ordered.additionalContext))
        }
        let sorted = try prompt(tools, .init())
        #expect(sorted != fixture.text)
        // Sorted: `function` before `type`, `description` before `name`
        // before `parameters`, and the properties by name.
        for (first, second) in [("{\"function\": {", "\"type\": \"function\"}"),
                                ("\"description\": \"Current weather", "\"name\": \"get_weather\""),
                                ("\"name\": \"get_weather\"", "\"parameters\": {"),
                                ("\"amount\": {", "\"from\": {"), ("\"from\": {", "\"to\": {")] {
            let lower = try #require(sorted.range(of: first)).lowerBound
            let upper = try #require(sorted.range(of: second)).lowerBound
            #expect(lower < upper, "\(first) before \(second)")
        }
        for layout in layouts {
            #expect(try prompt(layout, controls.templateJSON) == fixture.text)
            #expect(try prompt(layout, .init()) == sorted)
        }

        // A body whose sender sorted every object (today's coordinator
        // re-encodes what it forwards that way) renders those declarations as
        // sent, which is the sorted prompt above: one prompt per body, not
        // the request's own order.
        let object = try JSONSerialization.jsonObject(with: fixture.body)
        let sortedBody = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let resent = try Self.decoded(sortedBody, coordinator: true)
        #expect(resent.controls.templateJSON.declarations?.count == 2)
        let resentPrepared = try ToolChoicePromptPolicy.prepare(resent.request, modelType: Self.modelType)
        let resentInput = try ProviderPromptContractPipeline.templateInput(
            prepared: resentPrepared, request: resent.request, modelType: Self.modelType,
            templateControls: resent.controls)
        #expect(try Self.encoded(resentInput) == sorted)
    }
}

/// The token IDs of the served path (`PromptPreparationProbe`, the admission
/// decode through the native encoder and the artifact's tokenizer) equal the
/// official render's, with and without a prompt-cache scope. Run with
/// `DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR=<Qwen4-35B-A3B snapshot>` (tokenizer
/// and config files only; no weights are read); a second run under
/// `SWIFT_DETERMINISTIC_HASHING=1` repeats it with another hash seed.
@Suite("Qwen4 tool declaration order, real tokenizer",
       .enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR"] != nil))
struct Qwen4ToolDeclarationOrderRealTokenizerTests {
    @Test func theServedPathRendersTheOfficialIDs() async throws {
        let fixture = try Qwen4ToolDeclarationOrderTests.fixture()
        let directory = URL(fileURLWithPath: try #require(
            ProcessInfo.processInfo.environment["DARKBLOOM_TEST_QWEN4_TOKENIZER_DIR"]))
        let tokenizer = try await LocalTokenizerLoader().load(from: directory)
        let probe = try PromptPreparationProbe(body: fixture.body, modelType: Qwen4ToolDeclarationOrderTests.modelType)
        #expect(try probe.promptTokens(tokenizer: tokenizer, promptCacheScope: nil) == fixture.ids)
        for _ in 0..<2 {
            #expect(try probe.promptTokens(tokenizer: tokenizer, promptCacheScope: "tool-order") == fixture.ids)
        }
    }
}
