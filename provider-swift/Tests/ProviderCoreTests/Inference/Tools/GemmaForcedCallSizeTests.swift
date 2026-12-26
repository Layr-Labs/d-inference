// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// A forced Gemma 4 call whose grammar passes `GemmaByteNFABuilder.maxStates`
/// is served under a compacted one (`GemmaByteNFABuilder.forced`), not
/// refused; a grammar within the limit stays as it was.
@Suite("Gemma forced call: grammars past the state limit", .serialized)
struct GemmaForcedCallSizeTests {
    typealias JSON = MLXLMCommon.JSONValue
    typealias Walk = GemmaGrammarTextTests

    static let text: JSON = .object(["type": .string("string")])
    static let whole: JSON = .object(["type": .string("integer")])
    static let number: JSON = .object(["type": .string("number")])
    static let flag: JSON = .object(["type": .string("boolean")])

    static func object(_ properties: [String: JSON], required: [String]? = nil) -> JSON {
        .object([
            "type": .string("object"), "properties": .object(properties),
            "required": .array((required ?? properties.keys.sorted()).map { .string($0) }),
        ])
    }

    static func texts(_ names: String...) -> [String: JSON] {
        Dictionary(uniqueKeysWithValues: names.map { ($0, text) })
    }

    static func list(_ items: JSON, minItems: Int? = nil, maxItems: Int? = nil) -> JSON {
        var schema: [String: JSON] = ["type": .string("array"), "items": items]
        schema["minItems"] = minItems.map { .int($0) }
        schema["maxItems"] = maxItems.map { .int($0) }
        return .object(schema)
    }

    static func tool(_ name: String, _ properties: [String: JSON], required: [String]? = nil) -> OpenAITool {
        OpenAITool(function: .init(
            name: name, description: "A test tool", parameters: object(properties, required: required)))
    }

    static func fields(_ count: Int) -> [String: JSON] {
        Dictionary(uniqueKeysWithValues: (0 ..< count).map { ("field_\($0)", text) })
    }

    /// `count` lists of objects, each with a title and a list of texts.
    static func nested(_ count: Int, minItems: Int? = nil) -> OpenAITool {
        let group = object(["title": text, "tags": list(text)])
        return tool("save_groups", Dictionary(uniqueKeysWithValues: (0 ..< count).map {
            ("group_\($0)", list(group, minItems: minItems))
        }))
    }

    /// Everyday tool lists, and whether each one's grammar is within the limit as written.
    static let everyday: [(name: String, tools: [OpenAITool], fits: Bool)] = {
        let question = object(texts("question", "correct_answer", "explanation")
            .merging(["options": list(text)]) { $1 })
        let party = object(texts("name", "address", "tax_id"))
        let todo = tool("todo_write", ["todos": list(object(texts("content", "status", "id")))])
        return [
            ("weather", [tool("get_weather", ["city": text, "unit": .object([
                "type": .string("string"), "enum": .array([.string("c"), .string("f")])])], required: ["city"])], true),
            ("calendar entry", [tool("create_event", texts("title", "start", "end", "notes")
                .merging(["guests": list(object(texts("name", "email")))]) { $1 }, required: ["title", "start"])], true),
            ("to-do list", [todo], true),
            ("text edits", [tool("multi_edit", ["file_path": text, "edits": list(object(
                texts("old_string", "new_string").merging(["replace_all": flag]) { $1 }))])], true),
            ("quiz", [tool("save_quiz", ["title": text, "questions": list(question)])], true),
            ("invoice", [tool("save_invoice", [
                "number": text, "date": text, "seller": party, "buyer": party, "notes": text,
                "items": list(object(["description": text, "quantity": number, "price": number, "tax": number])),
            ])], true),
            ("quiz with tags and hints", [tool("save_quiz", ["title": text, "questions": list(object(
                texts("question", "correct_answer", "explanation").merging([
                    "options": list(text), "tags": list(text), "hints": list(text)]) { $1 }))])], false),
            ("lesson plan", [tool("save_lesson", [
                "title": text, "summary": text, "questions": list(question),
                "sections": list(object(["heading": text, "points": list(text), "examples": list(text)])),
            ])], false),
            ("contact extraction", [tool("save_contacts", [
                "people": list(object(texts("name", "role", "company", "notes")
                    .merging(["phones": list(text), "emails": list(text)]) { $1 }, required: ["name"])),
                "companies": list(object(["name": text, "site": text, "products": list(text)], required: ["name"])),
            ])], false),
            ("recipe", [tool("save_recipe", [
                "name": text, "ingredients": list(object(texts("name", "amount", "unit"))),
                "steps": list(object(["text": text, "tips": list(text), "tools": list(text)])),
            ])], false),
            ("eight assistant tools", [
                tool("read_file", ["path": text, "offset": whole, "limit": whole], required: ["path"]),
                tool("write_file", texts("path", "content")),
                tool("search", texts("query", "path", "glob"), required: ["query"]),
                tool("run", ["command": text, "timeout": whole, "cwd": text], required: ["command"]),
                todo,
                tool("multi_edit", ["path": text, "edits": list(object(texts("old", "new")))]),
                tool("ask", ["questions": list(object([
                    "question": text, "header": text, "options": list(object(texts("label", "description")))]))]),
                tool("fetch", texts("url", "prompt")),
            ], false),
        ]
    }()

    static func constraint(_ tools: [OpenAITool]) throws -> any CBv2TokenConstraint {
        let request = OpenAIChatCompletionRequest(
            model: "gemma-4-test", messages: [.init(role: .user, content: .text("go"))],
            tools: tools, toolChoice: .mode(.required), maxTokens: Walk.budget)
        let prepared = try ToolChoicePromptPolicy.prepare(request, modelType: "gemma4_text")
        return try #require(try ToolConstraintFactory.make(
            prepared: prepared, request: request, tokenizer: Walk.tokenizer,
            modelContext: .init(modelId: request.model, modelType: "gemma4_text"),
            defaultMaxTokens: Walk.budget, stopTokenIDs: [GemmaByteTokenizer.eos]))
    }

    static func compiled(_ tools: [OpenAITool]) throws -> [CompiledToolSchema] {
        try ToolConstraintSchemaCompiler.compile(tools: tools, mode: .required)
    }

    static func same(_ a: GemmaByteNFA, _ b: GemmaByteNFA) -> Bool {
        a.start == b.start && a.accepting == b.accepting && a.minBytesToAccept == b.minBytesToAccept
            && a.nodes.count == b.nodes.count && zip(a.nodes, b.nodes).allSatisfy { x, y in
                x.epsilon == y.epsilon && x.permissiveStringLoop == y.permissiveStringLoop
                    && x.edges.map(\.range) == y.edges.map(\.range)
                    && x.edges.map(\.destination) == y.edges.map(\.destination)
            }
    }

    /// Every list is served. One within the limit has the very grammar `build`
    /// gives it, so its answers cannot change; one past it has a small one.
    @Test func everydayToolListsAreServed() throws {
        for list in Self.everyday {
            _ = try Self.constraint(list.tools)
            let tools = try Self.compiled(list.tools)
            let served = try GemmaByteNFABuilder.forced(tools: tools, allowsParallel: true)
            var builder = GemmaByteNFABuilder()
            if list.fits {
                let written = try builder.build(tools: tools, allowsParallel: true)
                #expect(Self.same(served, written), "\(list.name)")
            } else {
                #expect(throws: GemmaByteNFABuilder.stateLimitError, "\(list.name)") {
                    _ = try builder.build(tools: tools, allowsParallel: true)
                }
                #expect(served.nodes.count < 10_000, "\(list.name): \(served.nodes.count) states")
            }
        }
    }

    /// Lists in lists: the compacted grammar keeps line breaks, tabs and `<`,
    /// takes more than `maxArrayItems` items and holds the declaration.
    @Test func compactedListsHoldTheDeclaration() throws {
        let constraint = try Self.constraint([Self.nested(3)])
        func quoted(_ value: String) -> String { "<|\"|>\(value)<|\"|>" }
        func row(tags: Int, title: String = "t") -> String {
            "{tags:[\((0 ..< tags).map { quoted("\($0)") }.joined(separator: ","))],title:\(quoted(title))}"
        }
        func call(_ first: String) -> [Int] {
            GemmaByteTokenizer.tokens(
                "<|tool_call>call:save_groups{group_0:[\(first)],group_1:[],group_2:[\(row(tags: 0))]}<tool_call|>")
        }
        #expect(Walk.accepts(constraint, call(row(tags: 2, title: "one\n\ttwo <b>three</b>"))))
        #expect(Walk.accepts(constraint, call(row(tags: 40))))
        #expect(Walk.accepts(constraint, call(Array(repeating: row(tags: 1), count: 20).joined(separator: ","))))
        #expect(!Walk.accepts(constraint, call(row(tags: 1) + ",")), "a comma needs another item")
        #expect(!Walk.accepts(constraint, call("{tags:[]}")), "title is required")
        #expect(!Walk.accepts(constraint, call(quoted("text"))), "the items are objects")
        #expect(!Walk.accepts(constraint, call(row(tags: 1, title: "<tool_call|>"))))
    }

    @Test func compactedListsKeepMinItems() throws {
        let constraint = try Self.constraint([Self.nested(3, minItems: 2)])
        func call(_ rows: Int) -> [Int] {
            let list = Array(repeating: "{tags:[],title:<|\"|>t<|\"|>}", count: rows).joined(separator: ",")
            return GemmaByteTokenizer.tokens(
                "<|tool_call>call:save_groups{group_0:[\(list)],group_1:[\(list)],group_2:[\(list)]}<tool_call|>")
        }
        for rows in [0, 1] { #expect(!Walk.accepts(constraint, call(rows)), "\(rows) items") }
        for rows in [2, 3, 17] { #expect(Walk.accepts(constraint, call(rows)), "\(rows) items") }
    }

    /// 16 to 64 tools, and how long each grammar takes to build.
    @Test func manyToolsAreServed() throws {
        let clock = ContinuousClock()
        for count in [16, 32, 64] {
            for fields in [4, 8, 12] {
                let tools = (0 ..< count).map { Self.tool("tool_\($0)", Self.fields(fields)) }
                let start = clock.now
                _ = try Self.constraint(tools)
                let took = start.duration(to: clock.now)
                print("forced Gemma grammar, \(count) tools with \(fields) texts: \(took)")
                #expect(took < .seconds(10))
            }
        }
    }

    /// Without lists to compact, more free text than the limit holds is narrowed
    /// to `GemmaGrammarText`'s earlier alphabet: such a call is served without
    /// line breaks, tabs or `<`.
    @Test func freeTextIsNarrowedOnlyWhenListsDoNotSuffice() throws {
        let tools = (0 ..< 64).map { Self.tool("tool_\($0)", Self.fields(8)) }
        let constraint = try Self.constraint(tools)
        func call(_ value: String) -> [Int] {
            let fields = (0 ..< 8).map { "field_\($0):<|\"|>\(value)<|\"|>" }.joined(separator: ",")
            return GemmaByteTokenizer.tokens("<|tool_call>call:tool_7{\(fields)}<tool_call|>")
        }
        #expect(Walk.accepts(constraint, call("plain text")))
        #expect(!Walk.accepts(constraint, call("two\nlines")))
    }

    /// Whatever the schema compiler admits fits: free text up to its cost
    /// ceiling, the shape whose states exceed its charge the most.
    @Test func theCostCeilingFits() throws {
        let tools = try Self.compiled((0 ..< 50).map { Self.tool("t\($0)", Self.fields(28)) })
        let served = try GemmaByteNFABuilder.forced(tools: tools, allowsParallel: true)
        #expect(served.nodes.count <= GemmaByteNFABuilder.maxStates)
    }

    /// Only a forced call compacts; `auto` still goes on without its grammar.
    @Test func otherCallersStillSeeTheLimit() throws {
        let vocabulary = try Walk.tokenizer.gemmaVocabulary(stopTokenIDs: [GemmaByteTokenizer.eos])
        let tools = try Self.compiled([Self.nested(3)])
        #expect(throws: GemmaByteNFABuilder.stateLimitError) {
            _ = try ToolConstraintFactory.cachedGemmaAutoCallConstraint(
                tools: tools, allowsParallel: true, maxTokens: Walk.budget, tokenizer: Walk.tokenizer,
                stopTokenIDs: [GemmaByteTokenizer.eos], vocabulary: vocabulary, cacheScope: nil)
        }
    }

    /// A forced call the grammar cannot hold is refused under a reason.
    @Test func aRefusalNamesItsReason() throws {
        let marker = Self.tool("mark", ["value": .object([
            "type": .string("string"), "enum": .array([.string("<|tool_call>")])])])
        do {
            _ = try Self.constraint([marker])
            Issue.record("expected a refusal")
        } catch {
            #expect(InferenceRefusalReason(promptRefusal: error) == .unsupportedForcedToolChoice)
        }
    }
}
