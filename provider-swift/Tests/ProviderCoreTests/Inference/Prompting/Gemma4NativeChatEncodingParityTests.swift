// Copyright © 2026 Eigen Labs.
//
// Parity oracle for the native Gemma 4 chat renderer (`Gemma4NativeChatEncoder`)
// against both served Gemma 4 chat templates rendered with swift-jinja exactly
// as the production `LocalTokenizerBridge` does: the qat template (sha256
// 94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413, 16934 bytes)
// and the non-qat 26B/8-bit template (sha256
// 85a08664d16d8f3be4416c92427b3ac10df1024ac566cc0b4bc3bab409393f98, 16448 bytes).
//
// ASSUMED NATIVE API (the single call site is `renderNative` below; if the
// owner lands a different spelling/return type, adjust only that helper):
//
//     enum Gemma4NativeChatEncoder {
//         static func render(
//             messages: [[String: any Sendable]],
//             tools: [[String: any Sendable]]?,
//             additionalContext: [String: any Sendable]?,
//             bosToken: String
//         ) throws -> String
//     }
//
// Inputs are the exact values the production bridge receives:
// `sanitizeJinjaMessages` + `ChatTemplateFixes.sanitizeTools` on the corpus
// dictionaries, then the same template context swift-transformers builds
// (`messages`, `add_generation_prompt` defaulting true and overridable via
// additionalContext, `tools` only when non-nil, additionalContext merged,
// tokenizer-config `bos_token` overriding last), with the template compiled
// from `normalizeSwiftJinjaTemplate(renderingToolArgumentNulls(source))` and
// `Template.Options(lstripBlocks: true, trimBlocks: true)`.
//
// Pure CPU: no model weights, no GPU, no tokenization. 1,164 deterministic
// cases live in `Fixtures/Gemma4/parity_corpus.json` (generator:
// `scripts/generate_gemma4_parity_corpus_v2.py`); every case is
// rendered through both pinned templates and requires byte-for-byte equality.

import CoreFoundation
import Crypto
import Foundation
import Jinja
import Testing

@testable import ProviderCore

@Suite("Gemma4 native chat encoding parity (served template oracle)")
struct Gemma4NativeChatEncodingParityTests {

    static let templateSHA256 =
        "94899c0f917d93f6fe81c95744d1e8ddab2d21d39228d2e4aec1fb2a25bff413"
    static let templateByteCount = 16934
    static let nonQATTemplateSHA256 =
        "85a08664d16d8f3be4416c92427b3ac10df1024ac566cc0b4bc3bab409393f98"
    static let nonQATTemplateByteCount = 16448
    static let modelType = "gemma4_text"
    static let defaultBOSToken = "<bos>"

    /// `Tests/ProviderCoreTests/Fixtures/Gemma4` resolved from this source file.
    private static let fixtureDirectory: URL = {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Prompting
            .deletingLastPathComponent()  // Inference
            .deletingLastPathComponent()  // ProviderCoreTests
            .appendingPathComponent("Fixtures/Gemma4", isDirectory: true)
    }()

    private static var templateURL: URL {
        fixtureDirectory.appendingPathComponent("chat_template.jinja")
    }

    private static var nonQATTemplateURL: URL {
        fixtureDirectory.appendingPathComponent("chat_template_nonqat.jinja")
    }

    private static var corpusURL: URL {
        fixtureDirectory.appendingPathComponent("parity_corpus.json")
    }

    // MARK: - Corpus

    struct ParityCase: Sendable {
        let id: String
        let category: String
        let description: String
        let messages: [[String: any Sendable]]
        let tools: [[String: any Sendable]]?
        let additionalContext: [String: any Sendable]?
        let bosToken: String
    }

    /// JSONSerialization -> production `decodeToolCallArguments`/`asSendable`
    /// dynamic types: JSON booleans become Swift `Bool`, JSON numbers stay
    /// `NSNumber` (so 0/1/1.0 reach swift-jinja as NSNumber, which its
    /// `Value(any:)` casts to Int before Bool, exactly like the request path).
    private static func convertValue(_ value: Any) -> any Sendable {
        if value is NSNull { return NSNull() }
        if let string = value as? String { return string }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
            return number
        }
        if let array = value as? [Any] {
            return array.map { convertValue($0) } as [any Sendable]
        }
        if let dictionary = value as? [String: Any] {
            return convertDictionary(dictionary)
        }
        return String(describing: value)
    }

    private static func convertDictionary(_ raw: [String: Any]) -> [String: any Sendable] {
        var output: [String: any Sendable] = [:]
        output.reserveCapacity(raw.count)
        for (key, value) in raw {
            output[key] = convertValue(value)
        }
        return output
    }

    private static func loadCorpus() throws -> [ParityCase] {
        let data = try Data(contentsOf: corpusURL)
        let root = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any],
            "parity_corpus.json is not a JSON object")
        #expect(root["schema"] as? String == "darkbloom-gemma4-native-chat-parity-v1")
        #expect(root["template_sha256"] as? String == Self.templateSHA256)
        #expect((root["cases"] as? [Any])?.count == (root["case_count"] as? Int))
        let rawCases = try #require(root["cases"] as? [[String: Any]], "corpus has no cases array")
        return try rawCases.map { raw in
            let id = try #require(raw["id"] as? String, "case missing id")
            let category = try #require(raw["category"] as? String, "\(id) missing category")
            let description = try #require(raw["description"] as? String, "\(id) missing description")
            let rawMessages = try #require(raw["messages"] as? [[String: Any]], "\(id) messages must be an array")
            let messages = rawMessages.map { convertDictionary($0) }

            let tools: [[String: any Sendable]]?
            if let rawTools = raw["tools"], !(rawTools is NSNull) {
                let entries = try #require(rawTools as? [Any], "\(id) tools must be an array")
                tools = entries.map { item in
                    (convertValue(item) as? [String: any Sendable]) ?? [:]
                }
            } else {
                tools = nil
            }

            let additionalContext: [String: any Sendable]?
            if let rawContext = raw["additional_context"], !(rawContext is NSNull) {
                let dictionary = try #require(rawContext as? [String: Any], "\(id) additional_context must be an object")
                additionalContext = convertDictionary(dictionary)
            } else {
                additionalContext = nil
            }

            let bosToken = (raw["bos_token"] as? String) ?? Self.defaultBOSToken
            return ParityCase(
                id: id, category: category, description: description,
                messages: messages, tools: tools, additionalContext: additionalContext,
                bosToken: bosToken)
        }
    }

    // MARK: - Swift-jinja oracle (production LocalTokenizerBridge pipeline)

    private static func compiledTemplate(
        url: URL
    ) throws -> Template {
        let source = try String(contentsOf: url, encoding: .utf8)
        let prepared = HFTemplateFilters.bindingFilters(
            in: NemotronTemplateFilters.bindingFilters(
                in: normalizeSwiftJinjaTemplate(renderingToolArgumentNulls(source)),
                modelType: modelType),
            modelType: modelType, environment: [:])
        return try Template(prepared, with: .init(lstripBlocks: true, trimBlocks: true))
    }

    /// swift-transformers' `PreTrainedTokenizer.applyChatTemplate` context
    /// construction (and `PromptTokenCache.render`): defaults, then tools when
    /// non-nil, then additionalContext (which may override
    /// `add_generation_prompt`), then the tokenizer-config special tokens.
    private static func renderJinja(
        template: Template,
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?,
        bosToken: String
    ) throws -> String {
        var context: [String: Value] = try [
            "messages": .array(messages.map { try Value(any: $0) }),
            "add_generation_prompt": .boolean(true),
        ]
        if let tools {
            context["tools"] = try .array(tools.map { try Value(any: $0) })
        }
        if let additionalContext {
            for (key, value) in additionalContext {
                context[key] = try Value(any: value)
            }
        }
        context["bos_token"] = .string(bosToken)
        return try template.render(context)
    }

    // MARK: - Native renderer call site (adjust here if the API changes)

    private static func renderNative(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?,
        bosToken: String,
        template: Gemma4NativeChatEncoder.ServedTemplate = .qat
    ) throws -> String {
        try Gemma4NativeChatEncoder.render(
            messages: messages, tools: tools,
            additionalContext: additionalContext, bosToken: bosToken, template: template)
    }

    // MARK: - Diagnostics

    /// Byte index of the first difference with escaped UTF-8 context around it.
    private static func firstDifference(expected: String, native: String) -> String {
        let expectedBytes = Array(expected.utf8)
        let nativeBytes = Array(native.utf8)
        var index = 0
        while index < expectedBytes.count, index < nativeBytes.count,
            expectedBytes[index] == nativeBytes[index]
        {
            index += 1
        }
        func snippet(_ bytes: [UInt8], around center: Int) -> String {
            let lower = max(0, center - 24)
            let upper = min(bytes.count, center + 24)
            let slice = Array(bytes[lower..<upper])
            let hex = slice.map { String(format: "%02x", $0) }.joined(separator: " ")
            let text = String(decoding: slice, as: UTF8.self)
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\t", with: "\\t")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "range \(lower)..<\(upper) hex=[\(hex)] text=\"\(text)\""
        }
        return "first differing byte \(index) (jinja \(expectedBytes.count) bytes, native \(nativeBytes.count) bytes); jinja \(snippet(expectedBytes, around: index)); native \(snippet(nativeBytes, around: index))"
    }

    // MARK: - Tests

    @Test func fixtureIsTheServedTemplate() throws {
        let data = try Data(contentsOf: Self.templateURL)
        #expect(data.count == Self.templateByteCount)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(sha == Self.templateSHA256)
        #expect(sha == Gemma4ToolConstraintContract.pinnedTemplateSHA256)
        #expect(Gemma4NativeChatEncoder.template(for: String(decoding: data, as: UTF8.self)) == .qat)
        #expect(Gemma4NativeChatEncoder.supportsTemplate(String(decoding: data, as: UTF8.self)))
        let directory = Self.templateURL.deletingLastPathComponent()
        for modelType in ["gemma4", "gemma4_text", "gemma4_vision"] {
            #expect(Gemma4ToolConstraintContract.isVerified(modelType: modelType, modelDirectory: directory),
                "served template must be recognized for \(modelType)")
        }
        #expect(!Gemma4ToolConstraintContract.isVerified(modelType: "qwen4_moe", modelDirectory: directory))
        #expect(!Gemma4ToolConstraintContract.isVerified(modelType: nil, modelDirectory: directory))

        let nonQATData = try Data(contentsOf: Self.nonQATTemplateURL)
        #expect(nonQATData.count == Self.nonQATTemplateByteCount)
        let nonQATSHA = SHA256.hash(data: nonQATData).map { String(format: "%02x", $0) }.joined()
        #expect(nonQATSHA == Self.nonQATTemplateSHA256)
        let nonQATSource = String(decoding: nonQATData, as: UTF8.self)
        #expect(Gemma4NativeChatEncoder.template(for: nonQATSource) == .nonQAT)
        #expect(Gemma4NativeChatEncoder.supportsTemplate(nonQATSource))
        #expect(Gemma4NativeChatEncoder.template(for: nonQATSource + "\n") == nil)
        #expect(!Gemma4NativeChatEncoder.supportsTemplate(nonQATSource + "\n"))
        #expect(PromptContractIdentity.gemma4NativeEncoderTemplateSHA256s
            == Set([Self.templateSHA256, Self.nonQATTemplateSHA256]))
        // The two pinned artifacts are distinct templates with distinct output.
        let qatTemplate = try Self.compiledTemplate(url: Self.templateURL)
        let nonQATTemplate = try Self.compiledTemplate(url: Self.nonQATTemplateURL)
        let differentMessages: [[String: any Sendable]] = [
            ["role": "system", "content": [["type": "text", "text": "Be brief."]] as [any Sendable]],
            ["role": "user", "content": "Hi."],
        ]
        let sanitizedMessages = sanitizeJinjaMessages(differentMessages)
        let sanitizedTools = ChatTemplateFixes.sanitizeTools(nil)
        let qatRender = try Self.renderJinja(
            template: qatTemplate, messages: sanitizedMessages, tools: sanitizedTools,
            additionalContext: nil, bosToken: Self.defaultBOSToken)
        let nonQATRender = try Self.renderJinja(
            template: nonQATTemplate, messages: sanitizedMessages, tools: sanitizedTools,
            additionalContext: nil, bosToken: Self.defaultBOSToken)
        #expect(qatRender != nonQATRender, "qat and non-qat templates must be distinct artifacts")
        #expect(qatRender.contains("Be brief."))
        #expect(!nonQATRender.contains("Be brief."))
    }

    @Test func wrongTemplateVariantsAreNotRecognized() throws {
        let original = try String(contentsOf: Self.templateURL, encoding: .utf8)
        #expect(SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined() == Self.templateSHA256)
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemma4-template-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let url = temporary.appendingPathComponent("chat_template.jinja")

        let mutatedMarker = original.replacingOccurrences(
            of: "{%- macro strip_thinking(text) -%}",
            with: "{%- macro strip_thinking(text) -%} ")
        let variants: [(name: String, source: String)] = [
            ("appended newline", original + "\n"),
            ("appended space", original + " "),
            ("stripped trailing newline", original.hasSuffix("\n") ? String(original.dropLast()) : original + "\n"),
            ("whitespace-only macro mutation", mutatedMarker),
            ("renamed macro", original.replacingOccurrences(of: "format_argument", with: "format_argumen")),
            ("truncated template", String(original.prefix(original.count / 2))),
            ("unrelated template", "{{ bos_token }}{% for m in messages %}{{ m['role'] }}:{{ m['content'] }}\n{% endfor %}"),
        ]
        for variant in variants {
            #expect(variant.source != original, "\(variant.name) did not change the template")
            #expect(!Gemma4NativeChatEncoder.supportsTemplate(variant.source),
                "\(variant.name) must not be accepted by the native renderer")
            try Data(variant.source.utf8).write(to: url)
            #expect(Gemma4ToolConstraintContract.templateSHA256(at: temporary) != Self.templateSHA256,
                "\(variant.name) must not hash as the served template")
            #expect(!Gemma4ToolConstraintContract.isVerified(modelType: Self.modelType, modelDirectory: temporary),
                "\(variant.name) must not be recognized as the served template")
        }
        try Data(original.utf8).write(to: url)
        #expect(Gemma4ToolConstraintContract.isVerified(modelType: Self.modelType, modelDirectory: temporary))
        try FileManager.default.removeItem(at: url)
        #expect(Gemma4ToolConstraintContract.templateSHA256(at: temporary) == nil)
        #expect(!Gemma4ToolConstraintContract.isVerified(modelType: Self.modelType, modelDirectory: temporary))
    }

    @Test func corpusHasDistinctCasesAndRequiredCoverage() throws {
        let corpus = try Self.loadCorpus()
        #expect(corpus.count >= 1000, "corpus must carry 1000+ cases, got \(corpus.count)")
        #expect(Set(corpus.map(\.id)).count == corpus.count, "case ids must be distinct")
        #expect(Set(corpus.map(\.description)).count == corpus.count, "case descriptions must be distinct")
        let requiredCategories = [
            "core", "content_parts", "thinking", "tool_calls", "tool_results",
            "tools", "unicode_long", "bos", "fuzz", "vlm_media", "template_edges",
        ]
        let present = Set(corpus.map(\.category))
        for category in requiredCategories {
            #expect(present.contains(category), "missing category \(category)")
        }
        #expect(corpus.allSatisfy { !$0.id.isEmpty && !$0.description.isEmpty })
    }

    @Test func everyCorpusCaseRendersByteForByteIdentical() throws {
        let variants: [(variant: Gemma4NativeChatEncoder.ServedTemplate, url: URL)] = [
            (.qat, Self.templateURL), (.nonQAT, Self.nonQATTemplateURL),
        ]
        let corpus = try Self.loadCorpus()
        let caseCount = corpus.count
        var totalCompared = 0
        var failures: [String] = []
        failures.reserveCapacity(8)

        for (variant, url) in variants {
            let template = try Self.compiledTemplate(url: url)
            for testCase in corpus {
                // The production bridge receives already-sanitized messages and tools.
                let messages = sanitizeJinjaMessages(testCase.messages)
                let tools = ChatTemplateFixes.sanitizeTools(testCase.tools)

                let expected: String
                do {
                    expected = try Self.renderJinja(
                        template: template, messages: messages, tools: tools,
                        additionalContext: testCase.additionalContext, bosToken: testCase.bosToken)
                } catch {
                    failures.append(
                        "\(variant) \(testCase.id) [\(testCase.category)] swift-jinja render threw: \(error) — \(testCase.description)")
                    continue
                }

                let actual: String
                do {
                    actual = try Self.renderNative(
                        messages: messages, tools: tools,
                        additionalContext: testCase.additionalContext, bosToken: testCase.bosToken,
                        template: variant)
                } catch {
                    failures.append(
                        "\(variant) \(testCase.id) [\(testCase.category)] native render threw: \(error) — \(testCase.description)")
                    continue
                }

                totalCompared += 1
                if Array(expected.utf8) != Array(actual.utf8) {
                    failures.append(
                        "\(variant) \(testCase.id) [\(testCase.category)] \(Self.firstDifference(expected: expected, native: actual)) — \(testCase.description)")
                }
            }
        }

        let expectedCompared = caseCount * variants.count
        let shown = failures.prefix(20).joined(separator: "\n")
        let more = failures.count > 20 ? "\n… and \(failures.count - 20) more" : ""
        let summary = "parity oracle failed: \(failures.count) failure(s), \(totalCompared)/\(expectedCompared) renders compared byte-for-byte across \(variants.count) templates; \(caseCount < 1000 ? "need 1000+ cases" : "expected 0 mismatches")\n\(shown)\(more)"
        #expect(caseCount >= 1000 && totalCompared == expectedCompared && failures.isEmpty, "\(summary)")
        if failures.isEmpty {
            #expect(totalCompared == expectedCompared)
        }
    }

    @Test func nsnumberProductionDynamicTypesRenderByteForByte() throws {
        // Raw JSON object as `decodeToolCallArguments` returns it: JSON numbers
        // are NSNumber, JSON booleans are Swift Bool (pinned SDK asSendable).
        let raw = #"{"zero":0,"one":1,"two":2,"half":0.5,"zeroF":0.0,"oneF":1.0,"truth":true,"false":false,"nested":[0,1,1.0,0.5,true,false],"object":{"one":1,"zero":0}}"#
        let decoded = try #require(
            JSONSerialization.jsonObject(with: Data(raw.utf8), options: [.fragmentsAllowed]) as? [String: Any])
        let arguments = Self.convertDictionary(decoded)
        #expect(arguments["zero"] is NSNumber)
        #expect(arguments["one"] is NSNumber)
        #expect(arguments["half"] is NSNumber)
        #expect(arguments["truth"] is Bool)
        #expect(arguments["false"] is Bool)
        let call: [String: any Sendable] = [
            "id": "call_numbers", "type": "function",
            "function": [
                "name": "lookup",
                "arguments": arguments,
            ] as [String: any Sendable],
        ]
        let messages: [[String: any Sendable]] = [
            ["role": "user", "content": "Repeat the numbers."],
            [
                "role": "assistant", "content": "",
                "tool_calls": [call] as [any Sendable],
            ],
            [
                "role": "tool", "tool_call_id": "call_numbers", "name": "lookup",
                "content": #"{"value":"ok"}"#,
            ],
        ]
        let sanitizedMessages = sanitizeJinjaMessages(messages)
        let variants: [(Gemma4NativeChatEncoder.ServedTemplate, URL)] = [
            (.qat, Self.templateURL), (.nonQAT, Self.nonQATTemplateURL),
        ]
        for (variant, url) in variants {
            let template = try Self.compiledTemplate(url: url)
            let expected = try Self.renderJinja(
                template: template, messages: sanitizedMessages, tools: nil,
                additionalContext: nil, bosToken: Self.defaultBOSToken)
            let actual = try Self.renderNative(
                messages: sanitizedMessages, tools: nil,
                additionalContext: nil, bosToken: Self.defaultBOSToken, template: variant)
            #expect(Array(expected.utf8) == Array(actual.utf8), "\(variant) \(Self.firstDifference(expected: expected, native: actual))")
            #expect(actual.contains("one:1"), "NSNumber 1 must render as 1, not true")
            #expect(actual.contains("zero:0"), "NSNumber 0 must render as 0, not false")
            #expect(actual.contains("oneF:1"), "NSNumber 1.0 casts to Int 1 in swift-jinja")
            #expect(actual.contains("half:0.5"))
            #expect(actual.contains("truth:true"))
            #expect(actual.contains("false:false"))
        }
    }

    /// A deeper tool schema than the renderer's recursive depth guard admits
    /// declines with a thrown error so the bridge falls back to swift-jinja.
    @Test func nativeDeclinesSchemasPastTheDepthLimit() throws {
        func nestedSchema(depth: Int) -> [String: any Sendable] {
            var schema: [String: any Sendable] = [
                "type": "string", "description": "Leaf \(depth).",
            ]
            for level in stride(from: depth, through: 1, by: -1) {
                schema = [
                    "type": "object",
                    "description": "Level \(level).",
                    "properties": ["child_\(level)": schema] as [String: any Sendable],
                ]
            }
            return [
                "type": "function",
                "function": [
                    "name": "deep", "description": "Deep schema.",
                    "parameters": [
                        "type": "object",
                        "properties": ["root": schema] as [String: any Sendable],
                    ] as [String: any Sendable],
                ] as [String: any Sendable],
            ]
        }
        let messages: [[String: any Sendable]] = [["role": "user", "content": "q"]]
        let variants: [(Gemma4NativeChatEncoder.ServedTemplate, URL)] = [
            (.qat, Self.templateURL), (.nonQAT, Self.nonQATTemplateURL),
        ]
        for (variant, url) in variants {
            let template = try Self.compiledTemplate(url: url)
            let deepTools = [nestedSchema(depth: 70)]
            let expected = try Self.renderJinja(
                template: template, messages: messages,
                tools: ChatTemplateFixes.sanitizeTools(deepTools),
                additionalContext: nil, bosToken: Self.defaultBOSToken)
            #expect(!expected.isEmpty)
            #expect(throws: Gemma4NativeChatEncoderError.self) {
                _ = try Self.renderNative(
                    messages: messages, tools: deepTools, additionalContext: nil,
                    bosToken: Self.defaultBOSToken, template: variant)
            }
            // A shallow nested schema still renders natively.
            let shallowTools = [nestedSchema(depth: 4)]
            let shallowExpected = try Self.renderJinja(
                template: template, messages: messages,
                tools: ChatTemplateFixes.sanitizeTools(shallowTools),
                additionalContext: nil, bosToken: Self.defaultBOSToken)
            let shallowNative = try Self.renderNative(
                messages: messages, tools: shallowTools, additionalContext: nil,
                bosToken: Self.defaultBOSToken, template: variant)
            #expect(Array(shallowExpected.utf8) == Array(shallowNative.utf8))
        }
    }

    /// A non-mapping element inside `tool_calls` that a following tool message
    /// scans, or a non-mapping message supplied through `additionalContext`,
    /// makes swift-jinja throw at `.get(...)`; the native renderer must
    /// decline too (bridge falls back to the template) rather than serve a
    /// different prompt.
    @Test func nativeDeclinesNonMappingMessagesAndToolCallElementsWhereTemplateThrows() throws {
        let call: [String: any Sendable] = [
            "id": "call_raw", "type": "function",
            "function": ["name": "lookup", "arguments": [String: any Sendable]()] as [String: any Sendable],
        ]
        let toolCallMessages = sanitizeJinjaMessages([
            ["role": "user", "content": "q"],
            [
                "role": "assistant", "content": "",
                "tool_calls": [call, "not-a-mapping"] as [any Sendable],
            ],
            [
                "role": "tool", "tool_call_id": "call_raw", "name": "lookup",
                "content": "ok",
            ],
        ])
        let badOverrideMessages: [any Sendable] = [
            ["role": "user", "content": "q"] as [String: any Sendable], 7,
        ]
        let variants: [(Gemma4NativeChatEncoder.ServedTemplate, URL)] = [
            (.qat, Self.templateURL), (.nonQAT, Self.nonQATTemplateURL),
        ]
        for (variant, url) in variants {
            let template = try Self.compiledTemplate(url: url)
            #expect(throws: (any Error).self) {
                _ = try Self.renderJinja(
                    template: template, messages: toolCallMessages, tools: nil,
                    additionalContext: nil, bosToken: Self.defaultBOSToken)
            }
            #expect(throws: Gemma4NativeChatEncoderError.self) {
                _ = try Self.renderNative(
                    messages: toolCallMessages, tools: nil,
                    additionalContext: nil, bosToken: Self.defaultBOSToken, template: variant)
            }
            let overrideContext: [String: any Sendable] = ["messages": badOverrideMessages]
            #expect(throws: (any Error).self) {
                _ = try Self.renderJinja(
                    template: template, messages: [["role": "user", "content": "base"]],
                    tools: nil, additionalContext: overrideContext,
                    bosToken: Self.defaultBOSToken)
            }
            #expect(throws: Gemma4NativeChatEncoderError.self) {
                _ = try Self.renderNative(
                    messages: [["role": "user", "content": "base"]], tools: nil,
                    additionalContext: overrideContext, bosToken: Self.defaultBOSToken,
                    template: variant)
            }
            let nonArrayOverride: [String: any Sendable] = ["messages": "not-an-array"]
            #expect(throws: Gemma4NativeChatEncoderError.self) {
                _ = try Self.renderNative(
                    messages: [["role": "user", "content": "base"]], tools: nil,
                    additionalContext: nonArrayOverride, bosToken: Self.defaultBOSToken,
                    template: variant)
            }
        }
    }

    /// A tool message whose `content` is an array with a non-mapping item
    /// makes swift-jinja throw at `part.get('type')`; the native renderer must
    /// decline too (bridge falls back to the template) rather than serve a
    /// different prompt.
    @Test func nativeDeclinesToolContentArrayWithNonMappingItem() throws {
        let emptyArguments: [String: any Sendable] = [:]
        let function: [String: any Sendable] = ["name": "lookup", "arguments": emptyArguments]
        let call: [String: any Sendable] = [
            "id": "c1", "type": "function", "function": function,
        ]
        let toolParts: [any Sendable] = [
            "raw", ["type": "text", "text": "typed"] as [String: any Sendable],
        ]
        let messages: [[String: any Sendable]] = [
            ["role": "user", "content": "q"],
            [
                "role": "assistant", "content": "",
                "tool_calls": [call] as [any Sendable],
            ],
            [
                "role": "tool", "tool_call_id": "c1", "name": "lookup",
                "content": toolParts,
            ],
        ]
        let sanitizedMessages = sanitizeJinjaMessages(messages)
        for (variant, url) in [(Gemma4NativeChatEncoder.ServedTemplate.qat, Self.templateURL),
            (.nonQAT, Self.nonQATTemplateURL)]
        {
            let template = try Self.compiledTemplate(url: url)
            #expect(throws: (any Error).self) {
                _ = try Self.renderJinja(
                    template: template, messages: sanitizedMessages, tools: nil,
                    additionalContext: nil, bosToken: Self.defaultBOSToken)
            }
            #expect(throws: Gemma4NativeChatEncoderError.self) {
                _ = try Self.renderNative(
                    messages: sanitizedMessages, tools: nil, additionalContext: nil,
                    bosToken: Self.defaultBOSToken, template: variant)
            }
        }
    }
}
