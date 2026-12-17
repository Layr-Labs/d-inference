// Copyright © 2026 Eigen Labs.

import Crypto
import Foundation
import Jinja
import MLXLMServer
import Testing

@testable import ProviderCore

/// Qwen4-35B-A3B renders Qwen's compat chat template
/// (`Fixtures/Qwen4MoE/chat_template.jinja`, as served). Every case of
/// `template_parity_vectors.json` (`scripts/generate-qwen4-moe-template-vectors.py`)
/// is a request and the string Qwen's reference encoder (`encoding_qwen4.py`)
/// renders for it: system, user, assistant and tool turns, earlier reasoning,
/// tool declarations and calls, tool results out of order, every effort and
/// both thinking switches. Requests run through the production prompt
/// pipeline (`ProviderPromptContractPipeline.templateInput`) and render with
/// swift-jinja under the serving tokenizer's options. Tool declarations and
/// arguments always render as the encoder writes them (`json.dumps`, members
/// in the order the request sent them, arguments parsed from their JSON
/// strings), with non-ASCII text and `/` unescaped. Five cases come from the
/// encoder golden file. This establishes prompt-string parity, not token-ID parity: the encoder
/// tokenizes data segments without special tokens, a flat string cannot.
@Suite("Qwen4-35B-A3B compat template parity")
struct Qwen4MoETemplateParityTests {
    static let modelType = "qwen4_moe"

    private static func fixture(_ name: String, _ ext: String?) throws -> Data {
        let url = try #require(Bundle.module.url(
            forResource: name, withExtension: ext, subdirectory: "Fixtures/Qwen4MoE"))
        return try Data(contentsOf: url)
    }

    private static func vectors() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: fixture("template_parity_vectors", "json")) as? [String: Any])
    }

    @Test func fixtureIsTheServedCompatTemplate() throws {
        func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        // Qwen/Qwen4-35B-A3B tokenizer-compat/chat_template.jinja at c06f0c19
        // (33d8fe1c...) with the loop variable `call` renamed `tool_call_entry`.
        #expect(sha256(try Self.fixture("chat_template", "jinja"))
            == "1c3bba9282a5aaaceff19cee79dce64f311c608ccd6501b42748710f7f30f2aa")
        #expect(sha256(try Self.fixture("LICENSE", nil))
            == "bbedc3fda3305820b977265f01b8619d87570a6739de3a5582c3464840f1e57a")
        let vectors = try Self.vectors()
        #expect(vectors["schema"] as? String == "darkbloom-qwen4-moe-template-parity-v1")
        #expect((vectors["cases"] as? [Any])?.count == 18)
        #expect((vectors["template_cases"] as? [Any])?.count == 2)
    }

    /// Every request of the family takes the caller's JSON and Transformers'
    /// filters, asked or not; Flash-Next keeps its own rendering.
    @Test func callerJSONIsAlwaysOn() {
        for type in ["qwen4_moe", "qwen4_moe_text"] {
            #expect(TemplateJSONOrder.rendersCallerArguments(modelType: type))
            #expect(HFTemplateFilters.rendersOnlyWithTransformersFilters(modelType: type))
        }
        #expect(!TemplateJSONOrder.rendersCallerArguments(modelType: "qwen4_exp"))
    }

    @Test func requestsRenderAsTheReferenceEncoder() throws {
        let cases = try #require(try Self.vectors()["cases"] as? [[String: Any]])
        for fixture in cases {
            let name = try #require(fixture["name"] as? String)
            // The request's own bytes: its JSON member order is what renders.
            let body = Data(try #require(fixture["body_json"] as? String).utf8)
            let request = try ProviderLoop.decodeOpenAIRequest(body, modelType: Self.modelType)
            let controls = ProviderLoop.extractChatTemplateControls(from: body)
            let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: Self.modelType)
            let input = try ProviderPromptContractPipeline.templateInput(
                prepared: prepared, request: request, modelType: Self.modelType, templateControls: controls)
            let context = input.additionalContext ?? [:]
            for (key, expected) in try #require(fixture["context"] as? [String: Any]) {
                if expected is NSNull {
                    #expect(context[key] == nil, "\(name): \(key)")
                } else if let text = expected as? String {
                    #expect(context[key] as? String == text, "\(name): \(key)")
                } else {
                    #expect(context[key] as? Bool == expected as? Bool, "\(name): \(key)")
                }
            }
            let rendered = try Self.render(messages: input.messages.map { $0 as Any }, tools: input.tools, context: context)
            #expect(rendered == fixture["expected"] as? String, "\(name)")
        }
    }

    /// The media path hands the template symbolic placeholders
    /// (`Qwen3VLMessageGenerator`); decoded media stay outside the prompt.
    @Test func mediaPlaceholdersRenderAsTheReferenceEncoder() throws {
        let cases = try #require(try Self.vectors()["template_cases"] as? [[String: Any]])
        for fixture in cases {
            let messages = try #require(fixture["messages"] as? [[String: Any]])
            var context: [String: any Sendable] = [:]
            for (key, value) in try #require(fixture["context"] as? [String: Any]) {
                if let flag = value as? Bool { context[key] = flag }
            }
            let rendered = try Self.render(messages: messages.map { $0 as Any }, tools: nil, context: context)
            #expect(rendered == fixture["expected"] as? String, "\(fixture["name"] ?? "")")
        }
    }

    /// The scan-time check renders the served template on every canonical
    /// fixture, media included, so the model advertises `template_render_ok`.
    @Test func scanTimeRenderCheckPasses() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen4-moe-template-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Self.fixture("chat_template", "jinja").write(to: directory.appendingPathComponent("chat_template.jinja"))
        let config = try JSONSerialization.data(withJSONObject: Self.mediaConfiguration())
        try config.write(to: directory.appendingPathComponent("config.json"))
        let id = Qwen4ModelIdentity.qwen4MoEArtifactModelID
        #expect(ModelMediaPolicy.advertisesMedia(Self.mediaConfiguration(), modelID: id))
        #expect(TemplateRenderCheck.renderOK(at: directory, modelID: id) == true)
        #expect(TemplateRenderCheck.renderOK(at: directory) == true)
        // The upstream spelling, whose `call` loop variable swift-jinja
        // reserves, does not compile; the served artifact renames it.
        let served = try #require(String(data: try Self.fixture("chat_template", "jinja"), encoding: .utf8))
        try Data(served.replacingOccurrences(of: "tool_call_entry", with: "call").utf8)
            .write(to: directory.appendingPathComponent("chat_template.jinja"))
        #expect(TemplateRenderCheck.renderOK(at: directory, modelID: id) == false)
    }

    static func mediaConfiguration() -> [String: Any] {
        [
            "model_type": "qwen4_moe", "language_model_only": false,
            "text_config": ["model_type": "qwen4_moe_text", "hidden_size": 2048, "num_hidden_layers": 40],
            "vision_config": [
                "model_type": "qwen4_moe_vision", "deepstack_visual_indexes": [Any](), "depth": 27,
                "hidden_act": "gelu_pytorch_tanh", "hidden_size": 1152, "num_heads": 16, "out_hidden_size": 2048,
                "patch_size": 16, "spatial_merge_size": 2, "temporal_patch_size": 2,
            ] as [String: Any],
        ]
    }

    /// The serving tokenizer's render (`LocalTokenizerBridge`): the same
    /// template rewrites, filter bindings and compile options.
    static func render(
        messages: [Any], tools: [[String: any Sendable]]?, context: [String: any Sendable]
    ) throws -> String {
        let source = try #require(String(data: try fixture("chat_template", "jinja"), encoding: .utf8))
        let prepared = HFTemplateFilters.bindingFilters(
            in: NemotronTemplateFilters.bindingFilters(
                in: normalizeSwiftJinjaTemplate(renderingToolArgumentNulls(source)), modelType: modelType),
            modelType: modelType, environment: [:])
        let template = try Template(prepared, with: .init(lstripBlocks: true, trimBlocks: true))
        var values: [String: Value] = [
            "messages": .array(try messages.map { try Value(any: sanitizeMessageForJinja($0)) }),
            "add_generation_prompt": .boolean(true),
        ]
        if let tools { values["tools"] = .array(try tools.map { try Value(any: sanitizeForJinja($0)) }) }
        var merged = context
        for (key, value) in HFTemplateFilters.bindingContext(modelType: modelType, environment: [:]) ?? [:]
        where merged[key] == nil {
            merged[key] = value
        }
        for (key, value) in merged { values[key] = try Value(any: value) }
        return try template.render(values)
    }
}
