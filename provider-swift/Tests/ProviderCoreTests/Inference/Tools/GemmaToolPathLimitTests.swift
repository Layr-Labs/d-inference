// Copyright © 2026 Eigen Labs.
//
// The grammar of a Gemma 4 tool call holds at most `maxPathProperties`
// properties along one path (`GemmaByteNFABuilder`).

import Foundation
import Testing

@testable import ProviderCore

@Suite("Gemma tool path limit")
struct GemmaToolPathLimitTests {
    typealias Property = ToolValueSchema.Property

    static let limit = GemmaByteNFABuilder.maxPathProperties

    /// An object of `count` yes/no properties along one path: 128 a level, the next level hangs in
    /// the last one, in a list where `lists` is set. A debug build takes seconds for a whole grammar
    /// at the limit, longer with texts, and the path is as long with either.
    static func path(_ count: Int, lists: Bool = false) -> ToolValueSchema {
        var levels: [Int] = []
        var left = count
        while left > 0 {
            levels.append(min(ToolConstraintSchemaCompiler.maxProperties, left))
            left -= levels.last!
        }
        var inner: ToolValueSchema?
        for level in levels.reversed() {
            let properties = (0 ..< level).map { index -> Property in
                let holds = index == level - 1 ? inner : nil
                let held = holds.map { lists ? .array(items: $0, minItems: 0, maxItems: 1, nullable: false) : $0 }
                return Property(name: "p\(index)", schema: held ?? .boolean(values: nil, nullable: false), required: false)
            }
            inner = .object(properties: properties, allowsAdditional: false, nullable: false)
        }
        return inner!
    }

    /// On the large stack of `GemmaGrammarStack`, because a debug build needs more than the 512 KiB of a
    /// test's thread for a path at the limit. So these tests check the limit, not the stack a release build has left.
    static func forced(_ tools: [CompiledToolSchema], allowsParallel: Bool) throws -> GemmaByteNFA {
        try GemmaGrammarStack.run {
            try GemmaByteNFABuilder.forced(tools: tools, allowsParallel: allowsParallel)
        }
    }

    static func forced(_ parameters: ToolValueSchema) throws -> GemmaByteNFA {
        try forced([CompiledToolSchema(name: "f", parameters: parameters)], allowsParallel: false)
    }

    /// This thread has 512 KiB. A debug build fills them with a path at the limit, so without the large
    /// stack this test ends the process.
    @Test("a request's grammar at the limit is built, on the large stack", arguments: [false, true])
    func theRequestsThreadIsLeft(compacts: Bool) throws {
        try #require(Thread.current.stackSize < GemmaGrammarStack.bytes)
        _ = try GemmaToolCallTokenConstraint(
            mode: .required, tools: [CompiledToolSchema(name: "f", parameters: Self.path(Self.limit))],
            allowsParallel: false, maxTokens: GemmaGrammarTextTests.budget,
            vocabulary: GemmaGrammarTextTests.tokenizer.gemmaVocabulary(stopTokenIDs: [GemmaByteTokenizer.eos]),
            masksEnabled: false, compactsOversized: compacts)
    }

    @Test("one property more is refused", arguments: [false, true])
    func onePropertyMoreIsRefused(lists: Bool) {
        #expect(throws: GemmaByteNFABuilder.pathLimitError) {
            try Self.forced(Self.path(Self.limit + 1, lists: lists))
        }
    }

    @Test("the largest declaration the compiler takes is refused, not built")
    func theLargestDeclarationIsRefused() {
        let largest = ToolConstraintSchemaCompiler.maxProperties * (ToolConstraintSchemaCompiler.maxDepth + 1)
        #expect(throws: GemmaByteNFABuilder.pathLimitError) { try Self.forced(Self.path(largest)) }
    }

    @Test("properties side by side don't add up")
    func sideBySideIsNoPath() throws {
        // A list without `maxItems` writes its item 16 times.
        let copies = ToolConstraintSchemaCompiler.maxArrayItems
        let list = ToolValueSchema.array(
            items: Self.path(Self.limit / copies + 1), minItems: 0, maxItems: nil, nullable: false)
        _ = try Self.forced(.object(
            properties: [Property(name: "rows", schema: list, required: true)], allowsAdditional: false, nullable: false))
        // Several tools lie beside each other too.
        let half = Self.path(Self.limit / 2 + 1)
        _ = try Self.forced(["f", "g"].map { CompiledToolSchema(name: $0, parameters: half) }, allowsParallel: true)
    }
}
