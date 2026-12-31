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

    enum Kind: CaseIterable, Sendable {
        case text, truth, mixed

        func leaf(_ index: Int) -> ToolValueSchema {
            let truth: Bool = self == .truth || self == .mixed && index.isMultiple(of: 2)
            return truth ? .boolean(values: nil, nullable: false) : .string(values: nil, nullable: false)
        }
    }

    /// An object of `count` properties along one path: `width` a level, the next
    /// level hangs in the last one, in a list where `lists` is set.
    static func path(_ count: Int, _ kind: Kind, width: Int = 128, required: Bool = false, lists: Bool = false)
        -> ToolValueSchema
    {
        var levels: [Int] = []
        var left = count
        while left > 0 {
            levels.append(min(width, left))
            left -= levels.last!
        }
        var inner: ToolValueSchema?
        for level in levels.reversed() {
            let properties = (0 ..< level).map { index -> Property in
                let holds = index == level - 1 ? inner : nil
                let held = holds.map { lists ? .array(items: $0, minItems: 0, maxItems: 1, nullable: false) : $0 }
                return Property(name: "p\(index)", schema: held ?? kind.leaf(index), required: required)
            }
            inner = .object(properties: properties, allowsAdditional: false, nullable: false)
        }
        return inner!
    }

    /// On the large stack prompts are rendered on, because a debug build needs more than the 512 KiB of a
    /// test's thread for a path at the limit. So these tests check the limit, not the stack a release build has left.
    static func forced(_ tools: [CompiledToolSchema], allowsParallel: Bool) throws -> GemmaByteNFA {
        try TemplateRenderStack.run {
            try GemmaByteNFABuilder.forced(tools: tools, allowsParallel: allowsParallel)
        }
    }

    static func forced(_ parameters: ToolValueSchema) throws -> GemmaByteNFA {
        try forced([CompiledToolSchema(name: "f", parameters: parameters)], allowsParallel: false)
    }

    @Test("a path at the limit builds, one property more is refused", arguments: Kind.allCases, [false, true])
    func thePathIsLimited(kind: Kind, required: Bool) throws {
        for lists in [false, true] {
            do {
                _ = try Self.forced(Self.path(Self.limit, kind, required: required, lists: lists))
            } catch let error as ToolConstraintSchemaError {
                #expect(error == GemmaByteNFABuilder.stateLimitError, "only the states may end it at the limit")
            }
            #expect(throws: GemmaByteNFABuilder.pathLimitError) {
                try Self.forced(Self.path(Self.limit + 1, kind, required: required, lists: lists))
            }
        }
    }

    @Test("the largest declaration the compiler takes is refused, not built")
    func theLargestDeclarationIsRefused() {
        let largest = ToolConstraintSchemaCompiler.maxProperties * (ToolConstraintSchemaCompiler.maxDepth + 1)
        for kind in Kind.allCases {
            #expect(throws: GemmaByteNFABuilder.pathLimitError) { try Self.forced(Self.path(largest, kind)) }
        }
    }

    @Test("properties side by side don't add up")
    func sideBySideIsNoPath() throws {
        // A list without `maxItems` writes its item 16 times: 640 properties, 40 along any path.
        let item = Self.path(40, .truth)
        let list = ToolValueSchema.array(items: item, minItems: 0, maxItems: nil, nullable: false)
        _ = try Self.forced(.object(
            properties: [Property(name: "rows", schema: list, required: true)], allowsAdditional: false, nullable: false))
        // Several tools and the objects of one object's properties lie beside each other too.
        let tools = (0 ..< 8).map { CompiledToolSchema(name: "f\($0)", parameters: Self.path(Self.limit / 4, .truth)) }
        _ = try Self.forced(tools, allowsParallel: true)
        let beside = (0 ..< 10).map { Property(name: "o\($0)", schema: Self.path(100, .truth), required: false) }
        _ = try Self.forced(.object(properties: beside, allowsAdditional: false, nullable: false))
    }
}
