import Foundation
import MLXLMCommon
import MLXLMServer
@testable import ProviderCore
import Testing

private struct ASCIIConstraintTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        text.utf8.map(Int.init)
    }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        String(decoding: tokenIds.compactMap {
            $0 >= 0 && $0 < 128 ? UInt8($0) : nil
        }, as: UTF8.self)
    }
    func convertTokenToId(_ token: String) -> Int? {
        if token == "<eos>" { return 128 }
        let bytes = Array(token.utf8)
        return bytes.count == 1 ? Int(bytes[0]) : nil
    }
    func convertIdToToken(_ id: Int) -> String? {
        if id == 128 { return "<eos>" }
        guard id >= 0, id < 128, let scalar = UnicodeScalar(id) else { return nil }
        return String(Character(scalar))
    }
    let bosToken: String? = nil
    let eosToken: String? = "<eos>"
    let unknownToken: String? = nil
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [] }
}

private final class CountingConstraintTokenizer:
    MLXLMCommon.Tokenizer, @unchecked Sendable
{
    private let base = ASCIIConstraintTokenizer()
    private let lock = NSLock()
    private var convertCalls = 0

    var conversionCount: Int {
        lock.withLock { convertCalls }
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        base.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        base.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        base.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        lock.withLock { convertCalls += 1 }
        if id == 0 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return base.convertIdToToken(id)
    }

    var bosToken: String? { base.bosToken }
    var eosToken: String? { base.eosToken }
    var unknownToken: String? { base.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        try base.applyChatTemplate(
            messages: messages, tools: tools,
            additionalContext: additionalContext)
    }
}

private struct WideConstraintTokenizer: MLXLMCommon.Tokenizer {
    private let base = ASCIIConstraintTokenizer()

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        base.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        base.decode(tokenIds: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        base.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        if id < 129 { return base.convertIdToToken(id) }
        return id < 5_000 ? "a" : nil
    }

    var bosToken: String? { base.bosToken }
    var eosToken: String? { base.eosToken }
    var unknownToken: String? { base.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        try base.applyChatTemplate(
            messages: messages, tools: tools,
            additionalContext: additionalContext)
    }
}

@Suite("Gemma CBv2 tool constraints", .serialized)
struct GemmaToolConstraintTests {
    private static let realGemmaModelID =
        "mlx-community/gemma-4-26B-A4B-it-qat-4bit"
    private static var hasRealGemmaTokenizerFixture: Bool {
        ModelScanner.resolveLocalPath(modelID: realGemmaModelID) != nil
    }

    private let tokenizer = TokenizerHandle(
        ASCIIConstraintTokenizer(),
        toolConstraintContractVerified: true)

    @Test("tool grammar accepts only exact Gemma types and pinned template bytes")
    func pinnedTemplateContract() throws {
        #expect(Gemma4ToolConstraintContract.supports(modelType: "gemma4_text"))
        #expect(!Gemma4ToolConstraintContract.supports(modelType: "gemma4_assistant_v2"))
        #expect(!Gemma4ToolConstraintContract.supports(modelType: nil))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("drifted template".utf8).write(
            to: directory.appendingPathComponent("chat_template.jinja"))
        #expect(
            !Gemma4ToolConstraintContract.isVerified(
                modelType: "gemma4_text",
                modelDirectory: directory))
    }

    private func tool(
        name: String = "weather",
        parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "city": .object(["type": .string("string")]),
            ]),
            "required": .array([.string("city")]),
            "additionalProperties": .bool(false),
        ])
    ) -> OpenAITool {
        OpenAITool(function: .init(
            name: name, description: "Weather", parameters: parameters))
    }

    /// Automatic requests declare their tools `strict`: without it, `auto`
    /// returns calls as generated and these tests exercise its validator.
    private func request(
        choice: OpenAIToolChoice,
        tools: [OpenAITool]? = nil,
        parallel: Bool = false
    ) -> OpenAIChatCompletionRequest {
        OpenAIChatCompletionRequest(
            model: "gemma-4-test",
            messages: [.init(role: .user, content: .text("weather"))],
            tools: (tools ?? [tool()]).map { declared in
                var declared = declared
                if case .mode(.auto) = choice { declared.function.strict = true }
                return declared
            },
            toolChoice: choice,
            parallelToolCalls: parallel,
            maxTokens: 128)
    }

    @Test("required grammar admits only a complete schema-valid Gemma call")
    func requiredGrammar() throws {
        let request = request(choice: .mode(.required))
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let built = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128])
        let constraint = try #require(built)

        let output =
            #"<|tool_call>call:weather{city:<|"|>Paris<|"|>}<tool_call|>"#
        var state = constraint.initialState
        for (offset, token) in output.utf8.map(Int.init).enumerated() {
            let allowed = constraint.allowedTokenIDs(
                state: state, remainingTokens: 128 - offset)
            #expect(allowed.contains(token), "token \(token) rejected at offset \(offset)")
            state = try #require(constraint.nextState(state: state, tokenID: token))
        }
        #expect(constraint.allowedTokenIDs(state: state, remainingTokens: 1) == [128])
        #expect(constraint.nextState(state: state, tokenID: 128) == -1)
    }

    @Test("free-form strings never admit ASCII control token shortcuts")
    func freeStringRejectsControlTokens() throws {
        let request = request(choice: .mode(.required))
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let constraint = try #require(try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128]))
        var state = constraint.initialState
        for token in #"<|tool_call>call:weather{city:<|"|>"#.utf8.map(Int.init) {
            state = try #require(
                constraint.nextState(state: state, tokenID: token))
        }
        #expect(
            !constraint.allowedTokenIDs(
                state: state, remainingTokens: 64
            ).contains(0x7F))
    }

    @Test("concurrent cold requests build one tokenizer vocabulary")
    func concurrentVocabularyBuildIsSingleFlight() async throws {
        let counted = CountingConstraintTokenizer()
        let handle = TokenizerHandle(counted)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    _ = try handle.gemmaVocabulary(stopTokenIDs: [128])
                }
            }
            try await group.waitForAll()
        }
        #expect(counted.conversionCount == 1_153)
    }

    @Test("named grammar rejects a different declared function")
    func namedChoiceFixesFunction() throws {
        let request = request(
            choice: .function(name: "weather"),
            tools: [tool(), tool(name: "forecast")])
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let built = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128])
        let constraint = try #require(built)
        var state = constraint.initialState
        let wrong = Array("<|tool_call>call:forecast".utf8).map(Int.init)
        var rejected = false
        for token in wrong {
            guard let next = constraint.nextState(state: state, tokenID: token) else {
                rejected = true
                break
            }
            state = next
        }
        #expect(rejected)
    }

    @Test("every allowed function branch fits the remaining token budget")
    func toolBranchBudgetViability() throws {
        let emptyParameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
        ])
        let short = tool(name: "a", parameters: emptyParameters)
        let long = tool(
            name: String(repeating: "z", count: 40),
            parameters: emptyParameters)
        var request = request(
            choice: .mode(.required),
            tools: [short, long])
        let shortestOutput = "<|tool_call>call:a{}<tool_call|>"
        request.maxTokens = shortestOutput.utf8.count + 3
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let constraint = try #require(try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: request.maxTokens!,
            stopTokenIDs: [128]))

        let prefix = "<|tool_call>call:"
        var state = constraint.initialState
        for token in prefix.utf8.map(Int.init) {
            state = try #require(
                constraint.nextState(state: state, tokenID: token))
        }
        let allowed = constraint.allowedTokenIDs(
            state: state,
            remainingTokens: request.maxTokens! - prefix.utf8.count)
        #expect(allowed.contains(Int(Character("a").asciiValue!)))
        #expect(!allowed.contains(Int(Character("z").asciiValue!)))
    }

    @Test("none grammar blocks both Gemma start tags while preserving text")
    func noneBlocksToolTags() throws {
        let request = request(choice: .mode(.none))
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let built = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128])
        let constraint = try #require(built)

        var state = constraint.initialState
        for token in "ordinary answer".utf8.map(Int.init) {
            state = try #require(constraint.nextState(state: state, tokenID: token))
        }
        #expect(constraint.nextState(state: state, tokenID: 128) == -1)

        state = constraint.initialState
        var rejected = false
        for token in "<|tool_call>".utf8.map(Int.init) {
            guard let next = constraint.nextState(state: state, tokenID: token) else {
                rejected = true
                break
            }
            state = next
        }
        #expect(rejected)
    }

    @Test("tool_choice none needs no sampler grammar off the Gemma contract")
    func noneDoesNotRequireGemmaContract() throws {
        let noneRequest = request(choice: .mode(.none))
        let nonePrepared = try ToolChoicePromptPolicy.prepare(noneRequest)
        // `none` is honored by hiding the tools plus post-generation
        // rejection, so no automaton is needed off the pinned contract.
        #expect(nonePrepared.tools == nil)
        let offContract = try ToolConstraintFactory.make(
            prepared: nonePrepared,
            request: noneRequest,
            tokenizer: tokenizer,
            modelContext: .init(modelId: "llama-3-test", modelType: "llama"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128])
        #expect(offContract == nil)
        let unverified = try ToolConstraintFactory.make(
            prepared: nonePrepared,
            request: noneRequest,
            tokenizer: TokenizerHandle(ASCIIConstraintTokenizer()),
            modelContext: .init(
                modelId: noneRequest.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128])
        #expect(unverified == nil)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["city": .string("Paris")])),
            ], prepared: nonePrepared)
        }

        // Grammar-compiled modes stay fail-closed off the contract.
        for choice in [OpenAIToolChoice.mode(.required), .function(name: "weather")] {
            let forced = request(choice: choice)
            let prepared = try ToolChoicePromptPolicy.prepare(forced)
            #expect(throws: MultiModelBatchSchedulerEngineError.self, "\(choice)") {
                _ = try ToolConstraintFactory.make(
                    prepared: prepared,
                    request: forced,
                    tokenizer: self.tokenizer,
                    modelContext: .init(
                        modelId: "llama-3-test", modelType: "llama"),
                    defaultMaxTokens: 128,
                    stopTokenIDs: [128])
            }
        }

        // A Gemma-capable model keeps the real no-tool automaton.
        let onContract = try ToolConstraintFactory.make(
            prepared: nonePrepared,
            request: noneRequest,
            tokenizer: tokenizer,
            modelContext: .init(
                modelId: noneRequest.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128])
        #expect(onContract is GemmaNoToolTokenConstraint)
    }

    @Test("unsupported constrained schema fails before engine submission")
    func unsupportedSchemaFailsClosed() {
        let unsupported: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "oneOf": .array([
                        .object(["type": .string("string")]),
                        .object(["type": .string("integer")]),
                    ]),
                ]),
            ]),
        ])
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(choice: .mode(.required), tools: [
                    tool(parameters: unsupported),
                ]))
        }
    }

    @Test("named choice compiles only the selected tool schema")
    func namedChoiceIgnoresUnsupportedUnselectedSchema() throws {
        let unsupported: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "pattern": .string("^x$"),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .function(name: "weather"),
                tools: [tool(), tool(name: "unused", parameters: unsupported)]))
        #expect(prepared.tools?.map(\.function.name) == ["weather"])
        #expect(prepared.compiledTools?.map(\.name) == ["weather"])

        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .function(name: "unused"),
                    tools: [tool(), tool(name: "unused", parameters: unsupported)]))
        }
    }

    @Test("missing and null schema types use the same structural defaults", arguments: [false, true])
    func structuralTypeInferenceMatchesCoordinator(explicitNull: Bool) throws {
        func untyped(_ fields: [String: MLXLMCommon.JSONValue]) -> MLXLMCommon.JSONValue {
            .object(explicitNull ? fields.merging(["type": .null]) { _, new in new } : fields)
        }
        let parameters = untyped([
            "properties": .object([
                "values": untyped([
                    "items": untyped([:]),
                    "maxItems": .int(2),
                ]),
            ]),
        ])
        let inferred = request(
            choice: .mode(.required),
            tools: [tool(parameters: parameters)])
        let prepared = try ToolChoicePromptPolicy.prepare(inferred)
        let compiled = try #require(prepared.compiledTools?.first)
        guard case .object(let properties, true, false) = compiled.parameters,
            let property = properties.first,
            case .array(let items, 0, let maxItems, false) = property.schema,
            case .string(nil, false) = items
        else {
            Issue.record("expected a non-null object containing an array of free strings")
            return
        }
        #expect(property.name == "values")
        #expect(maxItems == 2)
        #expect(!property.required)
    }

    /// An assertion the grammar cannot enforce fails closed with the forced
    /// widening off. On (`ForcedToolWiden`, F17d), Gemma 4 holds the call to
    /// the widened declaration, flagged so a strict or cut call is still
    /// checked against the declaration as written.
    @Test("unimplemented schema assertions never become prompt-only theater")
    func unknownSchemaKeywordFailsClosed() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "minProperties": .int(1),
        ])
        let forced = request(choice: .mode(.required), tools: [tool(parameters: parameters)])
        ForcedToolWiden.$override.withValue(false) {
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                _ = try ToolChoicePromptPolicy.prepare(forced)
            }
        }
        #expect(try ToolChoicePromptPolicy.prepare(forced).forcedSchemaWidened)
    }

    @Test("provider and coordinator share the grammar complexity ceiling")
    func grammarComplexityFailsBeforeVocabularyBuild() {
        var value: MLXLMCommon.JSONValue = .object([
            "type": .string("string"),
        ])
        for _ in 0 ..< 4 {
            value = .object([
                "type": .string("array"),
                "items": value,
                "maxItems": .int(16),
            ])
        }
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object(["value": value]),
        ])
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.required),
                    tools: [tool(parameters: parameters)]))
        }
    }

    @Test("stop sequence that makes a finite grammar impossible is rejected")
    func stopConflictFailsBeforeInference() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("string"),
                    "const": .string("END"),
                ]),
            ]),
            "required": .array([.string("value")]),
        ])
        var request = request(
            choice: .mode(.required),
            tools: [tool(parameters: parameters)])
        request.stop = ["END"]
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolConstraintFactory.make(
                prepared: prepared,
                request: request,
                tokenizer: tokenizer,
                modelContext: .init(
                    modelId: request.model, modelType: "gemma4_text"),
                defaultMaxTokens: 128,
                stopTokenIDs: [128])
        }
    }

    @Test("constrained stop automata have explicit count and byte bounds")
    func constrainedStopSetIsBounded() throws {
        var request = request(choice: .mode(.required))
        request.stop = ["a", "b", "c", "d", "e"]
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolConstraintFactory.make(
                prepared: prepared,
                request: request,
                tokenizer: tokenizer,
                modelContext: .init(
                    modelId: request.model, modelType: "gemma4_text"),
                defaultMaxTokens: 128,
                stopTokenIDs: [128])
        }
    }

    @Test("stop composition finds a safe completion in wide vocabularies")
    func stopCompositionSearchesBeyondHeuristicBreakers() throws {
        var request = request(choice: .mode(.required))
        request.stop = ["a<", "aa", "a0", "a_"]
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let constraint = try #require(try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: TokenizerHandle(
                WideConstraintTokenizer(),
                toolConstraintContractVerified: true),
            modelContext: .init(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128]))

        var state = constraint.initialState
        let prefix = #"<|tool_call>call:weather{city:<|"|>a"#
        for token in prefix.utf8.map(Int.init) {
            state = try #require(
                constraint.nextState(state: state, tokenID: token))
        }
        #expect(
            !constraint.allowedTokenIDs(
                state: state, remainingTokens: 20
            ).isEmpty)
    }

    @Test("finite strings cannot contain Gemma parser delimiters")
    func parserDelimiterFailsClosed() throws {
        for marker in [
            #"<|"|>"#, "<escape>", "<|tool_call>", "<tool_call|>",
            "<start_function_call>", "<end_function_call>",
        ] {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("string"),
                        "const": .string("bad\(marker)value"),
                    ]),
                ]),
                "required": .array([.string("value")]),
            ])
            let request = request(
                choice: .mode(.required),
                tools: [tool(parameters: parameters)])
            let prepared = try ToolChoicePromptPolicy.prepare(request)
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                _ = try ToolConstraintFactory.make(
                    prepared: prepared,
                    request: request,
                    tokenizer: tokenizer,
                    modelContext: .init(
                        modelId: request.model, modelType: "gemma4_text"),
                    defaultMaxTokens: 128,
                    stopTokenIDs: [128])
            }
        }
    }

    @Test("supported completion paths may exceed 256 tokens")
    func longCompletionPath() throws {
        let value = String(repeating: "x", count: 300)
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("string"),
                    "const": .string(value),
                ]),
            ]),
            "required": .array([.string("value")]),
        ])
        var request = request(
            choice: .mode(.required),
            tools: [tool(parameters: parameters)])
        request.maxTokens = 512
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let built = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 512,
            stopTokenIDs: [128])
        #expect(built != nil)
    }

    /// With the plain string alphabet (`DARKBLOOM_GEMMA_GRAMMAR_TEXT=0`); the
    /// wide alphabet, on by default since 0.11.0, is held to linear growth by
    /// `wideTextCompileGrowsLinearly`.
    @Test("128 optional properties compile within a bounded budget")
    func maximalOptionalSchemaIsLinear() throws {
        try GemmaGrammarText.$override.withValue(false) { try maximalOptionalSchemaCompiles(count: 128, within: .seconds(3)) }
    }

    /// The wide string alphabet (`GemmaGrammarText`, on by default since
    /// 0.11.0) builds a larger automaton per free string; 4x the strings must
    /// cost under 12x the time: never quadratic (16x), with room for the
    /// distance pass's extra sweeps and a loaded test host.
    @Test("the wide text alphabet compiles linearly in the number of strings")
    func wideTextCompileGrowsLinearly() throws {
        try GemmaGrammarText.$override.withValue(true) {
            let clock = ContinuousClock()
            let small = try clock.measure { try maximalOptionalSchemaCompiles(count: 32, within: .seconds(60)) }
            let large = try clock.measure { try maximalOptionalSchemaCompiles(count: 128, within: .seconds(60)) }
            #expect(large < small * 12, "32 strings: \(small), 128 strings: \(large)")
        }
    }

    private func maximalOptionalSchemaCompiles(count: Int, within ceiling: Duration) throws {
        var properties: [String: MLXLMCommon.JSONValue] = [:]
        for index in 0 ..< count {
            properties["p\(index)"] = .object(["type": .string("string")])
        }
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object(properties),
        ])
        let request = request(
            choice: .mode(.required),
            tools: [tool(parameters: parameters)])
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let clock = ContinuousClock()
        let start = clock.now
        let built = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128])
        #expect(built != nil)
        // CI runs this beside ~1,500 Swift tests and Metal work. Keep the
        // ceiling strict enough to catch nonlinear compilation while allowing
        // scheduler contention on shared macOS runners.
        #expect(start.duration(to: clock.now) < ceiling)
    }

    /// Optional `a` (null) and optional `b`, the next level down, repeated
    /// `depth` times: every `b` is reached both with and without `a` emitted
    /// before it, so a grammar that copies a property's value per path doubles
    /// at every level.
    private func nestedOptionalParameters(depth: Int) -> MLXLMCommon.JSONValue {
        var level: MLXLMCommon.JSONValue = .object(["type": .string("null")])
        for _ in 0 ..< depth {
            level = .object([
                "type": .string("object"),
                "properties": .object([
                    "a": .object(["type": .string("null")]),
                    "b": level,
                ]),
            ])
        }
        return level
    }

    private func gemmaStateCount(_ parameters: MLXLMCommon.JSONValue) throws -> Int {
        let compiled = try ToolConstraintSchemaCompiler.compile(
            tools: [tool(parameters: parameters)], mode: .required)
        var builder = GemmaByteNFABuilder()
        return try builder.build(tools: compiled, allowsParallel: false).nodes.count
    }

    @Test("nested optional objects compile once per property, not once per path")
    func nestedOptionalObjectsAreLinear() throws {
        let shallow = try gemmaStateCount(nestedOptionalParameters(depth: 4))
        let deep = try gemmaStateCount(nestedOptionalParameters(depth: 12))
        // Three times the levels may cost about three times the states; a
        // per-path copy costs 2^8 times as many.
        #expect(deep < shallow * 4)

        // The deepest shape the compiler accepts still compiles quickly.
        let request = request(
            choice: .mode(.required),
            tools: [tool(parameters: nestedOptionalParameters(
                depth: ToolConstraintSchemaCompiler.maxDepth))])
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let clock = ContinuousClock()
        let start = clock.now
        let built = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 512,
            stopTokenIDs: [128])
        #expect(built != nil)
        #expect(start.duration(to: clock.now) < .seconds(3))
    }

    @Test("a grammar over the state limit is refused while it is built")
    func stateLimitStopsConstruction() throws {
        // Built directly, past the compiler's cost ceiling: eight objects of
        // 128 properties, each a 32-value string enum (~800,000 states).
        let names = (0 ..< 128).map { "property_\($0)" }
        let leaf = ToolValueSchema.string(values: Array(names.prefix(32)), nullable: false)
        let object = ToolValueSchema.object(
            properties: names.map { .init(name: $0, schema: leaf, required: true) },
            allowsAdditional: false, nullable: false)
        let parameters = ToolValueSchema.object(
            properties: (0 ..< 8).map { .init(name: "o\($0)", schema: object, required: true) },
            allowsAdditional: false, nullable: false)
        var builder = GemmaByteNFABuilder()
        #expect(throws: GemmaByteNFABuilder.stateLimitError) {
            _ = try builder.build(
                tools: [CompiledToolSchema(name: "wide", parameters: parameters)],
                allowsParallel: false)
        }
        // Stopped within one value of the limit rather than after the whole grammar.
        #expect(builder.nodes.count < GemmaByteNFABuilder.maxStates + 10_000)
        // The refusal detail clients receive through `invalidToolPayload`.
        #expect(GemmaByteNFABuilder.stateLimitError == .unsupported(
            "compiled tool grammar exceeds the 100000-state safety limit"))
    }

    @Test("nullable branches count toward the grammar complexity ceiling")
    func nullableBranchesAreCharged() {
        var properties: [String: MLXLMCommon.JSONValue] = [:]
        for index in 0 ..< 128 {
            properties["p\(index)"] = .object([
                "type": .array([.string("string"), .string("null")]),
                "enum": .array([.null]),
            ])
        }
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object(properties),
        ])
        let tools = (0 ..< 64).map {
            tool(name: "tool\($0)", parameters: parameters)
        }
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(choice: .mode(.required), tools: tools))
        }
    }

    @Test("numeric grammar cannot exceed parser-representable bounds")
    func numericGrammarIsBounded() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object(["type": .string("integer")]),
            ]),
            "required": .array([.string("value")]),
        ])
        let request = request(
            choice: .mode(.required),
            tools: [tool(parameters: parameters)])
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let built = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: tokenizer,
            modelContext: .init(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128])
        let constraint = try #require(built)
        var state = constraint.initialState
        var rejected = false
        let output =
            "<|tool_call>call:weather{value:9999999999999999999}<tool_call|>"
        for token in output.utf8.map(Int.init) {
            guard let next = constraint.nextState(state: state, tokenID: token) else {
                rejected = true
                break
            }
            state = next
        }
        #expect(rejected)
    }

    @Test("number constants never round or trap during grammar rendering")
    func numberConstantsRequireExactRepresentation() {
        let unsupported: [MLXLMCommon.JSONValue] = [
            .int(9_007_199_254_740_993),
            .int(Int.max),
            .double(9_007_199_254_740_994.0),
            .double(-9_007_199_254_740_994.0),
            .double(0.10000000000000001),
        ]
        for value in unsupported {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("number"),
                        "const": value,
                    ]),
                ]),
            ])
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                _ = try ToolChoicePromptPolicy.prepare(
                    request(
                        choice: .mode(.required),
                        tools: [tool(parameters: parameters)]))
            }
        }
    }

    @Test("raw decimal and exponent number constants fail before inference")
    func rawNumberConstantSyntaxIsRejected() throws {
        for literal in ["1.0", "1e0"] {
            let body = """
                {
                  "model":"gemma-4-test",
                  "messages":[{"role":"user","content":"x"}],
                  "tools":[{"type":"function","function":{
                    "name":"calculate",
                    "parameters":{
                      "type":"object",
                      "properties":{"value":{"type":"number","const":\(literal)}}
                    }
                  }}],
                  "tool_choice":"required"
                }
                """
            let decoded = try JSONDecoder().decode(
                OpenAIChatCompletionRequest.self,
                from: Data(body.utf8))
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                _ = try ToolChoicePromptPolicy.prepare(decoded)
            }
        }
    }

    @Test("mathematical integer constants accept decimal and exponent spellings")
    func mathematicalIntegerConstantSyntaxIsAccepted() throws {
        for literal in [
            "1.0", "1e0", "-2.0", "-2e0", "9007199254740993.0",
        ] {
            let body = """
                {
                  "model":"gemma-4-test",
                  "messages":[{"role":"user","content":"x"}],
                  "tools":[{"type":"function","function":{
                    "name":"calculate",
                    "parameters":{
                      "type":"object",
                      "properties":{"value":{"type":"integer","const":\(literal)}}
                    }
                  }}],
                  "tool_choice":"required"
                }
                """
            let decoded = try JSONDecoder().decode(
                OpenAIChatCompletionRequest.self,
                from: Data(body.utf8))
            _ = try ToolChoicePromptPolicy.prepare(decoded)
        }
    }

    @Test("auto admits finite decimal enums and enforces them post-generation")
    func autoFiniteDecimalsAreAdmitted() throws {
        let body = """
            {
              "model":"gemma-4-test",
              "messages":[{"role":"user","content":"x"}],
              "tools":[{"type":"function","function":{
                "name":"calculate","strict":true,
                "parameters":{
                  "type":"object",
                  "properties":{
                    "value":{"type":"number","enum":[0.10000000000000001]}
                  }
                }
              }}],
              "tool_choice":"auto"
            }
            """
        let decoded = try JSONDecoder().decode(
            OpenAIChatCompletionRequest.self,
            from: Data(body.utf8))
        // `auto` compiles no grammar, so exact-render feasibility is
        // irrelevant: the decimal enum survives to the post-generation
        // validator, which compares JSON numbers mathematically.
        let prepared = try ToolChoicePromptPolicy.prepare(decoded)
        #expect(prepared.compiledTools == nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "calculate",
                arguments: ["value": .double(0.10000000000000001)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "calculate", arguments: ["value": .double(0.5)])),
            ], prepared: prepared)
        }
    }

    @Test("parallel policy and schema validator reject invalid auto output")
    func outputValidation() throws {
        let baseRequest = request(choice: .mode(.auto), parallel: false)
        let prepared = try ToolChoicePromptPolicy.prepare(baseRequest)
        let valid = ToolCall(function: .init(
            name: "weather", arguments: ["city": .string("Paris")]))
        try ToolConstraintValidation.validate([valid], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([valid, valid], prepared: prepared)
        }
        let invalid = ToolCall(function: .init(
            name: "weather", arguments: ["city": .int(1)]))
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([invalid], prepared: prepared)
        }

        let broadSchema: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "patternProperties": .object([
                "^city$": .object([
                    "oneOf": .array([
                        .object([
                            "type": .string("string"),
                            "const": .string("Paris"),
                        ]),
                        .object([
                            "type": .string("string"),
                            "const": .string("Tokyo"),
                        ]),
                    ]),
                ]),
            ]),
            "additionalProperties": .bool(false),
        ])
        let broadRequest = request(
            choice: .mode(.auto),
            tools: [tool(parameters: broadSchema)],
            parallel: false)
        let broadPrepared = try ToolChoicePromptPolicy.prepare(broadRequest)
        #expect(broadPrepared.compiledTools == nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["city": .string("Paris")])),
        ], prepared: broadPrepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["country": .string("FR")])),
            ], prepared: broadPrepared)
        }

        // `patternProperties` the validator decides in linear time (`JSPatternRegex`):
        // a name it matches is held to its schema, any other to the
        // `additionalProperties: false` fallback. Switched off, an undecided pattern
        // goes unenforced, and the fallback with it, because the property might
        // have matched it.
        let unsafePatternSchema: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "patternProperties": .object([
                "^(a+)+$": .object(["type": .string("string")]),
            ]),
            "additionalProperties": .bool(false),
        ])
        let unsafePrepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: unsafePatternSchema)],
                parallel: false))
        #expect(unsafePrepared.compiledTools == nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(name: "weather", arguments: ["aaa": .string("ok")])),
        ], prepared: unsafePrepared)
        let additionalRefused = JSPatternRegex.$override.withValue(true) {
            (try? ToolConstraintValidation.validate([
                .init(function: .init(name: "weather", arguments: ["zzz": .string("ok")])),
            ], prepared: unsafePrepared)) == nil
        }
        #expect(additionalRefused, "a name the pattern does not match is additional")
        try JSPatternRegex.$override.withValue(false) {
            for name in ["aaa", "zzz"] {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: [name: .string("ok")])),
                ], prepared: unsafePrepared)
            }
        }
    }

    @Test("auto asserts a regex the validator decides, and not one it cannot")
    func unevaluatableAutoRegexIsNotAsserted() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "code": .object([
                    "type": .string("string"),
                    "pattern": .string("^[a-z]+$"),
                    "minLength": .int(2),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(prepared.compiledTools == nil)
        // A character class is decided (`JSPatternRegex`): a value outside it fails.
        try ToolConstraintValidation.validate([
            .init(function: .init(name: "weather", arguments: ["code": .string("abc")])),
        ], prepared: prepared)
        let classRefused = JSPatternRegex.$override.withValue(true) {
            (try? ToolConstraintValidation.validate([
                .init(function: .init(name: "weather", arguments: ["code": .string("ABC-123")])),
            ], prepared: prepared)) == nil
        }
        #expect(classRefused)
        // Switched off, the literal-pattern subset cannot decide a character class,
        // and an undecided assertion is NOT asserted — never a failure.
        try JSPatternRegex.$override.withValue(false) {
            for value in ["abc", "ABC-123"] {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["code": .string(value)])),
                ], prepared: prepared)
            }
        }
        // Decidable assertions on the same node still bite.
        for invalid: MLXLMCommon.JSONValue in [.string("a"), .int(7)] {
            #expect(
                throws: MultiModelBatchSchedulerEngineError.self, "\(invalid)"
            ) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["code": invalid])),
                ], prepared: prepared)
            }
        }
    }

    @Test("auto admits every standard JSON-Schema construct unchanged")
    func standardAutoSchemasPrepareSuccessfully() throws {
        let schemas: [MLXLMCommon.JSONValue] = [
            .object([
                "type": .array([.string("string"), .string("integer")]),
            ]),
            .object([
                "oneOf": .array([
                    .object(["type": .string("string")]),
                    .object(["type": .string("integer")]),
                ]),
            ]),
            .object([
                "$ref": .string("#/$defs/Address"),
            ]),
            .object([
                "$dynamicRef": .string("#address"),
            ]),
            .object([
                "$recursiveRef": .string("#"),
            ]),
            .object([
                "if": .object([
                    "properties": .object([
                        "kind": .object(["const": .string("business")]),
                    ]),
                ]),
                "then": .object([
                    "required": .array([.string("tax_id")]),
                ]),
            ]),
            .object([
                "dependentRequired": .object([
                    "credit_card": .array([.string("billing_address")]),
                ]),
            ]),
            .object([
                "dependencies": .object([
                    "credit_card": .array([.string("billing_address")]),
                ]),
            ]),
            .object([
                "type": .string("object"),
                "unevaluatedProperties": .bool(false),
            ]),
            .object([
                "type": .string("array"),
                "items": .object(["type": .string("string")]),
                "unevaluatedItems": .bool(false),
            ]),
            .object([
                "enum": .array([.string("a"), .int(1)]),
            ]),
            .object([
                "minimum": .int(5),
                "minLength": .int(2),
            ]),
            .object([
                "not": .object(["type": .string("string")]),
            ]),
        ]
        for schema in schemas {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object(["value": schema]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            // `auto` has no grammar, so the schema must reach the
            // post-generation validator byte-for-byte.
            #expect(
                prepared.tools?.first?.function.parameters == parameters,
                "\(schema)")
            #expect(prepared.compiledTools == nil, "\(schema)")
        }
    }

    @Test("auto validates multi-type anyOf branches post-generation")
    func autoMultiTypeAnyOfValidatesEitherBranch() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "anyOf": .array([
                        .object([
                            "type": .string("string"), "minLength": .int(2),
                        ]),
                        .object([
                            "type": .string("integer"), "minimum": .int(10),
                        ]),
                    ]),
                    // Sibling render type pins the REAL wire shape: the
                    // normalizer injects the FIRST branch's type so templates
                    // can subscript `value['type']`.
                    "type": .string("string"),
                ]),
            ]),
            "required": .array([.string("value")]),
            "additionalProperties": .bool(false),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(prepared.compiledTools == nil)
        for value: MLXLMCommon.JSONValue in [.string("ok"), .int(11)] {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["value": value])),
            ], prepared: prepared)
        }
        for value: MLXLMCommon.JSONValue in [.string("x"), .int(9), .bool(true)] {
            #expect(
                throws: MultiModelBatchSchedulerEngineError.self, "\(value)"
            ) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["value": value])),
                ], prepared: prepared)
            }
        }
        // `required` still compiles a real grammar and still fails closed on
        // the multi-type union.
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.required),
                    tools: [tool(parameters: parameters)]))
        }
    }

    @Test("auto: $ref suppresses only the injected type, not author siblings")
    func autoRefBearingNodeEnforcesAuthorSiblings() throws {
        // The normalizer stamps `type: "string"` on $ref-only nodes so
        // templates can subscript the render type; the validator cannot
        // resolve the reference, so that injected type must not veto an
        // emission the REFERENCED schema accepts. Author-written siblings
        // are conjunctive with the reference (draft 2019-09+) and stay
        // enforced — a $ref beside a const must not disable the const.
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "p": .object([
                    "$ref": .string("#/$defs/P"),
                    "type": .string("string"),
                ]),
                "mode": .object([
                    "$ref": .string("#/$defs/M"),
                    "enum": .array([.string("fast"), .string("safe")]),
                    "type": .string("string"),
                ]),
            ]),
            "$defs": .object([
                "P": .object(["type": .string("object")]),
                "M": .object(["type": .string("string")]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(prepared.compiledTools == nil)
        // Injected type suppressed: an object emission for `p` passes.
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: [
                    "p": .object(["street": .string("Main")]),
                    "mode": .string("fast"),
                ])),
        ], prepared: prepared)
        // Author enum beside the $ref still bites.
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: [
                        "p": .string("ok"),
                        "mode": .string("reckless"),
                    ])),
            ], prepared: prepared)
        }
    }

    @Test("injected union render type does not veto non-first branches")
    func autoInjectedUnionRenderTypeDoesNotVetoBranches() throws {
        // The normalized wire shape: the sibling `type` is the render type
        // injected from the FIRST union branch.
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "anyOf": .array([
                        .object(["type": .string("string")]),
                        .object([
                            "type": .string("integer"), "minimum": .int(10),
                        ]),
                    ]),
                    "type": .string("string"),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        for value: MLXLMCommon.JSONValue in [.string("ok"), .int(11)] {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["value": value])),
            ], prepared: prepared)
        }
        // Branch assertions still bite: no branch admits 9 or a bool.
        for value: MLXLMCommon.JSONValue in [.int(9), .bool(true)] {
            #expect(
                throws: MultiModelBatchSchedulerEngineError.self, "\(value)"
            ) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["value": value])),
                ], prepared: prepared)
            }
        }
    }

    @Test("normalized mixed-type enum accepts every member")
    func autoNormalizedMixedEnumAcceptsEveryMember() throws {
        // A typeless {"enum":["a",1]} gets render type "string" injected
        // from its first member; finite-value identity subsumes typing.
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "enum": .array([.string("a"), .int(1)]),
                    "type": .string("string"),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        for value: MLXLMCommon.JSONValue in [.string("a"), .int(1)] {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["value": value])),
            ], prepared: prepared)
        }
        for value: MLXLMCommon.JSONValue in [.int(2), .string("b")] {
            #expect(
                throws: MultiModelBatchSchedulerEngineError.self, "\(value)"
            ) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["value": value])),
                ], prepared: prepared)
            }
        }
    }

    @Test("auto enforces if/then/else")
    func autoIfThenElseIsEnforced() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "credit_card": .object(["type": .string("string")]),
                "billing_address": .object(["type": .string("string")]),
            ]),
            "if": .object(["required": .array([.string("credit_card")])]),
            "then": .object([
                "required": .array([.string("billing_address")]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["credit_card": .string("4111")])),
            ], prepared: prepared)
        }
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: [
                    "credit_card": .string("4111"),
                    "billing_address": .string("1 Main St"),
                ])),
        ], prepared: prepared)
        try ToolConstraintValidation.validate([
            .init(function: .init(name: "weather", arguments: [:])),
        ], prepared: prepared)

        let withElse: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "card": .object(["type": .string("string")]),
                "cash": .object(["type": .string("string")]),
            ]),
            "if": .object(["required": .array([.string("card")])]),
            "else": .object(["required": .array([.string("cash")])]),
        ])
        let preparedElse = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: withElse)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["card": .string("visa")])),
        ], prepared: preparedElse)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["cash": .string("20")])),
        ], prepared: preparedElse)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(name: "weather", arguments: [:])),
            ], prepared: preparedElse)
        }
    }

    @Test("auto enforces dependentRequired")
    func autoDependentRequiredIsEnforced() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "credit_card": .object(["type": .string("string")]),
                "billing_address": .object(["type": .string("string")]),
            ]),
            "dependentRequired": .object([
                "credit_card": .array([.string("billing_address")]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["credit_card": .string("4111")])),
            ], prepared: prepared)
        }
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: [
                    "credit_card": .string("4111"),
                    "billing_address": .string("1 Main St"),
                ])),
        ], prepared: prepared)
        try ToolConstraintValidation.validate([
            .init(function: .init(name: "weather", arguments: [:])),
        ], prepared: prepared)
    }

    @Test("auto propertyNames enforces literal-safe assertions on keys")
    func autoPropertyNamesMaxLengthRejectsLongKey() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "propertyNames": .object(["maxLength": .int(3)]),
            "additionalProperties": .bool(true),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["abc": .int(1)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["toolong": .int(1)])),
            ], prepared: prepared)
        }
    }

    @Test("allOf does not suppress the sibling type assertion")
    func autoAllOfDoesNotSuppressSiblingType() throws {
        // allOf branches are conjunctive, so a render type derived from
        // branch one is implied by the conjunction; no exemption applies.
        for branch: MLXLMCommon.JSONValue in [
            .object(["type": .string("string")]),
            .object(["minimum": .int(0)]),
        ] {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "allOf": .array([branch]),
                        "type": .string("string"),
                    ]),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["value": .string("ok")])),
            ], prepared: prepared)
            #expect(
                throws: MultiModelBatchSchedulerEngineError.self, "\(branch)"
            ) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["value": .int(5)])),
                ], prepared: prepared)
            }
        }
    }

    @Test("auto enforces dependentSchemas while required stays fail-closed")
    func dependentSchemasAreEnforcedUnderAuto() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "credit_card": .object(["type": .string("string")]),
                "billing_address": .object(["type": .string("string")]),
            ]),
            "dependentSchemas": .object([
                "credit_card": .object([
                    "required": .array([.string("billing_address")]),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(prepared.compiledTools == nil)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["credit_card": .string("4111")])),
            ], prepared: prepared)
        }
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: [
                    "credit_card": .string("4111"),
                    "billing_address": .string("1 Main St"),
                ])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.required),
                    tools: [tool(parameters: parameters)]))
        }
    }

    @Test("auto enforces propertyNames while required stays fail-closed")
    func propertyNamesIsEnforcedUnderAuto() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "propertyNames": .object([
                "const": .string("allowed"),
            ]),
            "additionalProperties": .bool(true),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(prepared.compiledTools == nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["allowed": .int(1)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["anything": .int(1)])),
            ], prepared: prepared)
        }
        // `required` fails closed with the forced widening off; on (F17d) it is
        // held to the widened declaration and flagged.
        let forced = request(choice: .mode(.required), tools: [tool(parameters: parameters)])
        ForcedToolWiden.$override.withValue(false) {
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                _ = try ToolChoicePromptPolicy.prepare(forced)
            }
        }
        #expect(try ToolChoicePromptPolicy.prepare(forced).forcedSchemaWidened)
    }

    @Test("direct requests reject reserved boolean schema metadata")
    func directRequestRejectsReservedBooleanMetadata() {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("string"),
                    ToolSchemaNormalization.originalBooleanSchemaKey: .bool(true),
                ]),
            ]),
        ])
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]),
                allowInternalSchemaMetadata: false)
        }
        #expect(throws: Never.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]),
                allowInternalSchemaMetadata: true)
        }
    }

    @Test("auto pattern validation distinguishes keywords from property names")
    func autoPatternPropertyNameIsNotAKeyword() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "pattern": .object([
                    "type": .string("string"),
                    "pattern": .string("^city$"),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["pattern": .string("city")])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["pattern": .string("other")])),
            ], prepared: prepared)
        }
    }

    @Test("reserved-metadata walk fails closed beyond its depth bound")
    func reservedMetadataWalkFailsClosedBeyondBound() throws {
        // Within the bound, nesting depth alone is not forgery.
        var shallow: MLXLMCommon.JSONValue = .object([
            "type": .string("string"),
            "pattern": .string("^city$"),
        ])
        for _ in 0 ..< 20 {
            shallow = .array([shallow])
        }
        _ = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: .object([
                    "type": .string("array"),
                    "items": shallow,
                ]))]),
            allowInternalSchemaMetadata: false)

        // Beyond the bound the guard rejects rather than vouching for
        // content it never scanned: the normalizer's marker-folding walk is
        // depth-unbounded, so a forged marker below the guard's horizon
        // would otherwise fold upward into vouched shallow metadata.
        var forged: MLXLMCommon.JSONValue = .object([
            "type": .string("string"),
            ToolSchemaNormalization.originalBooleanSchemaKey: .bool(true),
        ])
        for _ in 0 ..< 40 {
            forged = .array([forged])
        }
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: .object([
                        "type": .string("array"),
                        "items": forged,
                    ]))]),
                allowInternalSchemaMetadata: false)
        }

        // A marker inside the bound is still forgery.
        var nested: MLXLMCommon.JSONValue = .object([
            "type": .string("string"),
            ToolSchemaNormalization.originalBooleanSchemaKey: .bool(true),
        ])
        for _ in 0 ..< 4 {
            nested = .object([
                "type": .string("array"),
                "items": nested,
            ])
        }
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: .object([
                        "type": .string("object"),
                        "properties": .object(["value": nested]),
                    ]))]),
                allowInternalSchemaMetadata: false)
        }
    }

    @Test("auto validation honors draft-04 tuple items and additionalItems")
    func autoTupleItemsValidation() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "coordinates": .object([
                    "type": .string("array"),
                    "items": .array([
                        .object(["type": .string("integer")]),
                        .object(["type": .string("string")]),
                    ]),
                    "additionalItems": .bool(false),
                ]),
            ]),
            "required": .array([.string("coordinates")]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(prepared.compiledTools == nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: [
                    "coordinates": .array([.int(7), .string("north")]),
                ])),
        ], prepared: prepared)
        for invalid in [
            MLXLMCommon.JSONValue.array([.string("north"), .int(7)]),
            .array([.int(7), .string("north"), .bool(true)]),
        ] {
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather",
                        arguments: ["coordinates": invalid])),
                ], prepared: prepared)
            }
        }
    }

    @Test("empty draft-04 tuples preserve additionalItems semantics")
    func autoEmptyTupleItemsValidation() throws {
        for (additionalItems, shouldPass) in [
            (MLXLMCommon.JSONValue?.none, true),
            (.some(.bool(false)), false),
        ] {
            var coordinateSchema: [String: MLXLMCommon.JSONValue] = [
                "type": .string("array"),
                "items": .array([]),
            ]
            coordinateSchema["additionalItems"] = additionalItems
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "coordinates": .object(coordinateSchema),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            let call = ToolCall(function: .init(
                name: "weather",
                arguments: ["coordinates": .array([.int(7)])]))
            if shouldPass {
                try ToolConstraintValidation.validate([call], prepared: prepared)
            } else {
                #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                    try ToolConstraintValidation.validate([call], prepared: prepared)
                }
            }
        }
    }

    @Test("auto integer validation accepts only integral finite doubles")
    func autoIntegerValidationAcceptsIntegralDoubles() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "count": .object(["type": .string("integer")]),
            ]),
            "required": .array([.string("count")]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["count": .double(1.0)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["count": .double(1.5)])),
            ], prepared: prepared)
        }
    }

    @Test("auto enum and const compare JSON numbers mathematically")
    func autoNumericFiniteValuesCompareAcrossRepresentations() throws {
        for assertion in [
            ("enum", MLXLMCommon.JSONValue.array([.int(1)])),
            ("const", MLXLMCommon.JSONValue.int(1)),
        ] {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("number"),
                        assertion.0: assertion.1,
                    ]),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            #expect(prepared.compiledTools == nil)
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["value": .double(1.0)])),
            ], prepared: prepared)
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["value": .double(2.0)])),
                ], prepared: prepared)
            }
        }
    }

    @Test("auto uniqueItems uses JSON Schema numeric equality")
    func autoUniqueItemsUsesSchemaEquality() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "values": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("number")]),
                    "uniqueItems": .bool(true),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: ["values": .array([.int(1), .double(2.0)])])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["values": .array([.int(1), .double(1.0)])])),
            ], prepared: prepared)
        }
    }

    @Test("JSON Schema string identity uses Unicode scalar sequences")
    func autoStringIdentityUsesUnicodeScalars() throws {
        let precomposed = "\u{E9}"
        let decomposed = "e\u{301}"
        let enumParameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("string"),
                    "enum": .array([.string(precomposed)]),
                    "minLength": .int(0),
                ]),
            ]),
        ])
        let enumPrepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: enumParameters)]))
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["value": .string(decomposed)])),
            ], prepared: enumPrepared)
        }

        let uniqueParameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "values": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "uniqueItems": .bool(true),
                ]),
            ]),
        ])
        let uniquePrepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: uniqueParameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: [
                    "values": .array([.string(precomposed), .string(decomposed)]),
                ])),
        ], prepared: uniquePrepared)
    }

    @Test("auto array contains and match bounds are enforced")
    func autoArrayContainsValidation() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "values": .object([
                    "type": .string("array"),
                    "contains": .object(["const": .int(1)]),
                    "minContains": .int(1),
                    "maxContains": .int(1),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: ["values": .array([.int(1), .int(2)])])),
        ], prepared: prepared)
        for invalid in [
            MLXLMCommon.JSONValue.array([.int(2)]),
            .array([.int(1), .int(1)]),
        ] {
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["values": invalid])),
                ], prepared: prepared)
            }
        }
    }

    @Test("auto numeric bounds preserve integer precision")
    func autoNumericBoundsPreserveIntegerPrecision() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("integer"),
                    "maximum": .int(9_007_199_254_740_992),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: ["value": .int(9_007_199_254_740_992)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["value": .int(9_007_199_254_740_993)])),
            ], prepared: prepared)
        }
        for (value, multiple) in [
            (Int.max, 3e-20),
            (9_007_199_254_740_992, 3e-40),
        ] {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("integer"),
                        "multipleOf": .double(multiple),
                    ]),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather",
                        arguments: ["value": .int(value)])),
                ], prepared: prepared)
            }
        }
        for multiple in [0.1, 1e-200] {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("integer"),
                        "multipleOf": .double(multiple),
                    ]),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["value": .int(1)])),
            ], prepared: prepared)
        }
    }

    @Test("auto integer multipleOf preserves precision")
    func autoIntegerMultipleOfPreservesPrecision() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("integer"),
                    "multipleOf": .int(2),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: ["value": .int(9_007_199_254_740_992)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["value": .int(9_007_199_254_740_993)])),
            ], prepared: prepared)
        }
    }

    @Test("auto decimal multipleOf preserves large integer precision")
    func autoDecimalMultipleOfPreservesLargeIntegerPrecision() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("integer"),
                    "multipleOf": .double(2.5),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: ["value": .int(9_007_199_254_740_990)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["value": .int(9_007_199_254_740_993)])),
            ], prepared: prepared)
        }
    }

    @Test("floating multipleOf uses exact decoded JSON decimals")
    func floatingMultipleOfUsesExactJSONDecimals() throws {
        let cases: [
            (
                multiple: MLXLMCommon.JSONValue,
                valid: MLXLMCommon.JSONValue,
                invalid: MLXLMCommon.JSONValue
            )
        ] = [
            (.int(1), .double(1), .double(1.0000000001)),
            (.double(0.1), .double(0.3), .double(0.30000000000000004)),
            (.double(1e-200), .double(1e-199), .double(1.0000000001e-199)),
            (.double(3e-40), .double(9e-40), .double(9.000000001e-40)),
            (.double(1e200), .double(1e200), .double(1.0000000000000001e200)),
        ]

        for testCase in cases {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("number"),
                        "multipleOf": testCase.multiple,
                    ]),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))

            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["value": testCase.valid])),
            ], prepared: prepared)
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather",
                        arguments: ["value": testCase.invalid])),
                ], prepared: prepared)
            }
        }
    }

    @Test("compiled integer enum preserves integral-double precision")
    func compiledIntegerEnumPreservesPrecision() throws {
        let allowed = 9_007_199_254_740_993
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("integer"),
                    "enum": .array([.int(allowed)]),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        #expect(prepared.compiledTools != nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["value": .int(allowed)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["value": .double(9_007_199_254_740_992.0)])),
            ], prepared: prepared)
        }
    }

    @Test("auto numeric bounds support the full finite Double range")
    func autoNumericBoundsSupportFullDoubleRange() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("number"),
                    "minimum": .double(1e199),
                    "maximum": .double(1e201),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: ["value": .double(1e200)])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["value": .double(1e202)])),
            ], prepared: prepared)
        }
    }

    @Test("auto validation honors draft-04 boolean exclusive bounds")
    func autoDraft04ExclusiveBounds() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("number"),
                    "minimum": .int(5),
                    "exclusiveMinimum": .bool(true),
                    "maximum": .int(10),
                    "exclusiveMaximum": .bool(true),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["value": .int(6)])),
        ], prepared: prepared)
        for boundary in [5, 10] {
            #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                try ToolConstraintValidation.validate([
                    .init(function: .init(
                        name: "weather", arguments: ["value": .int(boundary)])),
                ], prepared: prepared)
            }
        }
    }

    @Test("auto string bounds count Unicode code points")
    func autoStringBoundsUseUnicodeCodePoints() throws {
        let decomposed = "e\u{301}"
        for (assertion, bound, shouldPass) in [
            ("minLength", 2, true),
            ("maxLength", 1, false),
        ] {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("string"),
                        assertion: .int(bound),
                    ]),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            let call = ToolCall(function: .init(
                name: "weather", arguments: ["value": .string(decomposed)]))
            if shouldPass {
                try ToolConstraintValidation.validate([call], prepared: prepared)
            } else {
                #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                    try ToolConstraintValidation.validate([call], prepared: prepared)
                }
            }
        }
    }

    @Test("auto validation restores normalized boolean schema semantics")
    func autoBooleanSchemaSemanticsSurviveNormalization() throws {
        for accepts in [true, false] {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("string"),
                        ToolSchemaNormalization.originalBooleanSchemaKey:
                            .bool(accepts),
                    ]),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            #expect(prepared.compiledTools == nil)
            let call = ToolCall(function: .init(
                name: "weather", arguments: ["value": .int(7)]))
            if accepts {
                try ToolConstraintValidation.validate([call], prepared: prepared)
            } else {
                #expect(throws: MultiModelBatchSchedulerEngineError.self) {
                    try ToolConstraintValidation.validate([call], prepared: prepared)
                }
            }
        }
    }

    @Test("typeless finite schemas keep original semantics through normalization")
    func typelessFiniteSchemasSurviveNormalization() throws {
        let body = Data(
            """
            {"model":"gemma-4-test",
             "messages":[{"role":"user","content":"pick"}],
             "tools":[{"type":"function","function":{"name":"pick","strict":true,"parameters":{
               "type":"object",
               "properties":{
                 "count":{"const":1},
                 "level":{"enum":[1,2,null]},
                 "tag":{"enum":["a","b"]},
                 "score":{"minimum":5,"maximum":10}
               }}}}],
             "tool_choice":"auto"}
            """.utf8)
        let decoded = try ProviderLoop.decodeOpenAIRequest(body)
        let normalized = try #require(
            decoded.tools?.first?.function.parameters)
        guard case .object(let root) = normalized,
            case .object(let properties)? = root["properties"],
            case .object(let count)? = properties["count"],
            case .object(let level)? = properties["level"],
            case .object(let tag)? = properties["tag"],
            case .object(let score)? = properties["score"]
        else {
            Issue.record("normalized parameters lost their shape")
            return
        }
        #expect(count["type"] == .string("number"))
        #expect(level["type"] == .string("number"))
        #expect(level["nullable"] == .bool(true))
        #expect(tag["type"] == .string("string"))
        #expect(score["type"] == .string("number"))

        let prepared = try ToolChoicePromptPolicy.prepare(decoded)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "pick",
                arguments: [
                    "count": .int(1), "level": .null, "tag": .string("a"),
                    "score": .int(6),
                ])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "pick", arguments: ["count": .int(2)])),
            ], prepared: prepared)
        }
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "pick", arguments: ["score": .int(4)])),
            ], prepared: prepared)
        }
    }

    @Test("empty schemas keep allow-all semantics through normalization")
    func emptySchemasKeepAllowAllSemantics() throws {
        let body = Data(
            """
            {"model":"gemma-4-test",
             "messages":[{"role":"user","content":"pick"}],
             "tools":[{"type":"function","function":{"name":"pick","strict":true,"parameters":{
               "type":"object",
               "properties":{
                 "blob":{},
                 "nested":{"allOf":[{}],"description":"anything"}
               }}}}],
             "tool_choice":"auto"}
            """.utf8)
        let decoded = try ProviderLoop.decodeOpenAIRequest(body)
        let prepared = try ToolChoicePromptPolicy.prepare(decoded)
        // The render-only string rewrite must not become an authoritative
        // compiled grammar: auto falls back to raw allow-all validation.
        #expect(prepared.compiledTools == nil)
        for value: MLXLMCommon.JSONValue in [
            .int(7), .object(["k": .string("v")]), .string("text"), .null,
        ] {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "pick",
                    arguments: ["blob": value, "nested": value])),
            ], prepared: prepared)
        }

        // Direct (un-normalized) `{}` behaves identically.
        let direct = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: .object([
                    "type": .string("object"),
                    "properties": .object(["blob": .object([:])]),
                ]))]))
        #expect(direct.compiledTools == nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["blob": .int(7)])),
        ], prepared: direct)

        // Grammar modes keep compiling the marker rewrite as the free string
        // the original `{}` compiled to before the marker existed.
        let requiredBody = Data(
            """
            {"model":"gemma-4-test",
             "messages":[{"role":"user","content":"pick"}],
             "tools":[{"type":"function","function":{"name":"pick","parameters":{
               "type":"object",
               "properties":{"blob":{}}}}}],
             "tool_choice":"required"}
            """.utf8)
        let requiredPrepared = try ToolChoicePromptPolicy.prepare(
            try ProviderLoop.decodeOpenAIRequest(requiredBody))
        #expect(requiredPrepared.compiledTools != nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "pick", arguments: ["blob": .string("text")])),
        ], prepared: requiredPrepared)
    }

    @Test("property names compare by Unicode scalar sequence")
    func propertyNamesUseUnicodeScalars() throws {
        let precomposed = "\u{E9}"
        let decomposed = "e\u{301}"
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                precomposed: .object(["type": .string("string")]),
            ]),
            "required": .array([.string(precomposed)]),
            "additionalProperties": .bool(false),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: [precomposed: .string("ok")])),
        ], prepared: prepared)
        // A decomposed key is a DIFFERENT JSON property name: it neither
        // satisfies `required` nor escapes additionalProperties:false.
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: [decomposed: .string("ok")])),
            ], prepared: prepared)
        }
    }

    @Test("pattern literals compare by Unicode scalar sequence")
    func patternLiteralsUseUnicodeScalars() throws {
        let precomposed = "\u{E9}"
        let decomposed = "e\u{301}"
        for (pattern, value, shouldPass) in [
            ("^\(precomposed)$", precomposed, true),
            ("^\(precomposed)$", decomposed, false),
            ("^\(precomposed)", "\(decomposed)tail", false),
            ("\(precomposed)$", "head\(decomposed)", false),
            (precomposed, "a\(decomposed)b", false),
            (precomposed, "a\(precomposed)b", true),
        ] {
            let parameters: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("string"),
                        "pattern": .string(pattern),
                    ]),
                ]),
            ])
            let prepared = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.auto),
                    tools: [tool(parameters: parameters)]))
            let call = ToolCall(function: .init(
                name: "weather", arguments: ["value": .string(value)]))
            if shouldPass {
                try ToolConstraintValidation.validate([call], prepared: prepared)
            } else {
                #expect(
                    throws: MultiModelBatchSchedulerEngineError.self,
                    "pattern \(pattern) vs \(value)"
                ) {
                    try ToolConstraintValidation.validate([call], prepared: prepared)
                }
            }
        }
    }

    @Test("count bounds accept integral finite doubles")
    func countBoundsAcceptIntegralDoubles() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "name": .object([
                    "type": .string("string"),
                    "minLength": .double(1.0),
                ]),
                "list": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("integer")]),
                    "maxItems": .double(2.0),
                    "contains": .object(["const": .int(1)]),
                    "minContains": .double(1.0),
                ]),
            ]),
        ])
        let prepared = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.auto),
                tools: [tool(parameters: parameters)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather",
                arguments: [
                    "name": .string("a"),
                    "list": .array([.int(1), .int(2)]),
                ])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["name": .string("")])),
            ], prepared: prepared)
        }
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather",
                    arguments: ["list": .array([.int(1), .int(2), .int(3)])])),
            ], prepared: prepared)
        }
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["list": .array([.int(2)])])),
            ], prepared: prepared)
        }
    }

    @Test("constrained array bounds accept integral finite doubles")
    func constrainedArrayBoundsAcceptIntegralDoubles() throws {
        let parameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "values": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "minItems": .double(1.0),
                    "maxItems": .double(2.0),
                ]),
            ]),
        ])
        _ = try ToolChoicePromptPolicy.prepare(
            request(
                choice: .mode(.required),
                tools: [tool(parameters: parameters)]))

        var fractional = parameters
        if case .object(var root) = fractional,
            case .object(var properties)? = root["properties"],
            case .object(var values)? = properties["values"]
        {
            values["maxItems"] = .double(1.5)
            properties["values"] = .object(values)
            root["properties"] = .object(properties)
            fractional = .object(root)
        }
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            _ = try ToolChoicePromptPolicy.prepare(
                request(
                    choice: .mode(.required),
                    tools: [tool(parameters: fractional)]))
        }
    }

    @Test("nullable enum grammars admit null only when the enum contains null")
    func nullableEnumWithoutNullRejectsNull() throws {
        let withoutNull: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .array([.string("string"), .string("null")]),
                    "enum": .array([.string("ok")]),
                ]),
            ]),
            "required": .array([.string("value")]),
            "additionalProperties": .bool(false),
        ])
        let enumRequest = request(
            choice: .mode(.required), tools: [tool(parameters: withoutNull)])
        let prepared = try ToolChoicePromptPolicy.prepare(enumRequest)
        #expect(prepared.compiledTools != nil)
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["value": .string("ok")])),
        ], prepared: prepared)
        #expect(throws: MultiModelBatchSchedulerEngineError.self) {
            try ToolConstraintValidation.validate([
                .init(function: .init(
                    name: "weather", arguments: ["value": .null])),
            ], prepared: prepared)
        }

        // The compiled automaton must not open a null branch at the value
        // position: after `value:` only the enum's `<|"|>` opener is legal.
        let constraint = try #require(try ToolConstraintFactory.make(
            prepared: prepared,
            request: enumRequest,
            tokenizer: tokenizer,
            modelContext: .init(
                modelId: enumRequest.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [128]))
        var state = constraint.initialState
        for token in "<|tool_call>call:weather{value:".utf8.map(Int.init) {
            state = try #require(
                constraint.nextState(state: state, tokenID: token))
        }
        let allowed = constraint.allowedTokenIDs(
            state: state, remainingTokens: 64)
        #expect(!allowed.contains(Int(UInt8(ascii: "n"))))

        let withNull: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .array([.string("string"), .string("null")]),
                    "enum": .array([.string("ok"), .null]),
                ]),
            ]),
            "required": .array([.string("value")]),
            "additionalProperties": .bool(false),
        ])
        let nullPrepared = try ToolChoicePromptPolicy.prepare(
            request(choice: .mode(.required), tools: [tool(parameters: withNull)]))
        try ToolConstraintValidation.validate([
            .init(function: .init(
                name: "weather", arguments: ["value": .null])),
        ], prepared: nullPrepared)
    }

    @Test(
        "local production Gemma tokenizer compiles and accepts the canonical envelope",
        .enabled(if: Self.hasRealGemmaTokenizerFixture)
    )
    func realGemmaTokenizerIntegration() async throws {
        let directory = try #require(
            ModelScanner.resolveLocalPath(modelID: Self.realGemmaModelID))
        let loaded = try await LocalTokenizerLoader().load(from: directory)
        let handle = TokenizerHandle(
            loaded,
            toolConstraintContractVerified:
                Gemma4ToolConstraintContract.isVerified(
                    modelType: "gemma4_text",
                    modelDirectory: directory))
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-26b-qat-4bit",
            messages: [.init(role: .user, content: .text("weather"))],
            tools: [tool()],
            toolChoice: .mode(.required),
            parallelToolCalls: false,
            maxTokens: 128)
        let prepared = try ToolChoicePromptPolicy.prepare(request)
        let eos = try #require(loaded.eosTokenId)

        let clock = ContinuousClock()
        let start = clock.now
        let built = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: handle,
            modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [eos])
        let compileDuration = start.duration(to: clock.now)
        let constraint = try #require(built)
        let output =
            #"<|tool_call>call:weather{city:<|"|>Paris<|"|>}<tool_call|>"#
        let tokens = loaded.encode(text: output, addSpecialTokens: false)
        var state = constraint.initialState
        for (offset, token) in tokens.enumerated() {
            let allowed = constraint.allowedTokenIDs(
                state: state, remainingTokens: 128 - offset)
            #expect(allowed.contains(token), "real token \(token) rejected at \(offset)")
            state = try #require(constraint.nextState(state: state, tokenID: token))
        }
        #expect(constraint.nextState(state: state, tokenID: eos) == -1)
        #expect(compileDuration < .seconds(2))

        let cachedStart = clock.now
        _ = try ToolConstraintFactory.make(
            prepared: prepared,
            request: request,
            tokenizer: handle,
            modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [eos])
        #expect(cachedStart.duration(to: clock.now) < .milliseconds(100))

        let unicodeParameters: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .string("string"),
                    "const": .string("👩🏽‍💻"),
                ]),
            ]),
            "required": .array([.string("value")]),
        ])
        let unicodeRequest = OpenAIChatCompletionRequest(
            model: request.model,
            messages: request.messages,
            tools: [tool(parameters: unicodeParameters)],
            toolChoice: .mode(.required),
            parallelToolCalls: false,
            maxTokens: 128)
        let unicodePrepared = try ToolChoicePromptPolicy.prepare(unicodeRequest)
        let unicodeBuilt = try ToolConstraintFactory.make(
            prepared: unicodePrepared,
            request: unicodeRequest,
            tokenizer: handle,
            modelContext: .init(
                modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: 128,
            stopTokenIDs: [eos])
        let unicodeConstraint = try #require(unicodeBuilt)
        let unicodeOutput =
            #"<|tool_call>call:weather{value:<|"|>👩🏽‍💻<|"|>}<tool_call|>"#
        var unicodeState = unicodeConstraint.initialState
        for token in loaded.encode(
            text: unicodeOutput, addSpecialTokens: false)
        {
            unicodeState = try #require(
                unicodeConstraint.nextState(
                    state: unicodeState, tokenID: token))
        }
        #expect(
            unicodeConstraint.nextState(
                state: unicodeState, tokenID: eos) == -1)
    }
}
