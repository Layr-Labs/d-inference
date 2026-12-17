import Foundation
import MLXLMCommon
import MLXLMServer
@testable import ProviderCore
import Testing

@Suite("Typeless null tool schemas")
struct TypelessNullToolSchemasTests {
    /// The three typeless shapes, each beside the typed form the ingress
    /// repair (`ToolSchemaNormalization.ensureParameterTypes`) gives it.
    private static let shapes: [(typeless: MLXLMCommon.JSONValue, typed: MLXLMCommon.JSONValue)] = [
        (
            .object(["enum": .array([.string("a"), .null])]),
            .object(["type": .array([.string("string"), .string("null")]), "enum": .array([.string("a"), .null])])
        ),
        (.object(["enum": .array([.null])]), .object(["type": .string("null"), "enum": .array([.null])])),
        (.object(["const": .null]), .object(["type": .string("null"), "const": .null])),
    ]
    private static let grammarModes: [ToolConstraintMode] = [.required, .named("pick"), .none]

    private func tool(_ value: MLXLMCommon.JSONValue) -> OpenAITool {
        OpenAITool(function: .init(
            name: "pick", description: "Pick",
            parameters: .object([
                "type": .string("object"),
                "properties": .object(["value": value]),
                "required": .array([.string("value")]),
                "additionalProperties": .bool(false),
            ])))
    }

    private func compiled(_ value: MLXLMCommon.JSONValue, mode: ToolConstraintMode) throws -> String {
        let tools = try ToolConstraintSchemaCompiler.compile(tools: [tool(value)], mode: mode)
        return String(describing: try #require(tools.first).parameters)
    }

    @Test("off: the three typeless shapes stay refused under required, named and none")
    func offRefuses() {
        TypelessNullToolSchemas.$override.withValue(false) {
            for shape in Self.shapes {
                for mode in Self.grammarModes {
                    #expect(throws: ToolConstraintSchemaError.self) { _ = try compiled(shape.typeless, mode: mode) }
                }
            }
        }
    }

    @Test("on: each typeless shape compiles exactly as its typed form")
    func onCompilesAsTyped() throws {
        try TypelessNullToolSchemas.$override.withValue(true) {
            for shape in Self.shapes {
                for mode in Self.grammarModes {
                    let typeless = try compiled(shape.typeless, mode: mode)
                    let typed = try compiled(shape.typed, mode: mode)
                    #expect(typeless == typed)
                }
            }
        }
    }

    @Test("typed forms compile the same with the switch on or off")
    func typedUnchanged() throws {
        for shape in Self.shapes {
            for mode in Self.grammarModes {
                let off = try TypelessNullToolSchemas.$override.withValue(false) { try compiled(shape.typed, mode: mode) }
                let on = try TypelessNullToolSchemas.$override.withValue(true) { try compiled(shape.typed, mode: mode) }
                #expect(off == on)
            }
        }
    }

    @Test("auto requests are unchanged: the switch acts in grammar modes only")
    func autoUnchanged() {
        TypelessNullToolSchemas.$override.withValue(true) {
            for shape in Self.shapes {
                #expect(throws: ToolConstraintSchemaError.self) { _ = try compiled(shape.typeless, mode: .auto) }
            }
        }
    }

    @Test("only a typeless enum or const holding null is read, as the ingress repair reads it")
    func scope() {
        TypelessNullToolSchemas.$override.withValue(true) {
            #expect(TypelessNullToolSchemas.kind(of: ["const": .null], finiteValues: [.null]) == "null")
            #expect(TypelessNullToolSchemas.kind(
                of: ["enum": .array([.bool(true), .null])], finiteValues: [.bool(true), .null]) == "boolean")
            // Numbers are `number`, as in the repair, so an enum of numbers stays refused.
            #expect(TypelessNullToolSchemas.kind(
                of: ["enum": .array([.int(1), .null])], finiteValues: [.int(1), .null]) == "number")
            // No null, mixed types, a declared type or structure: the compiler's own reading.
            #expect(TypelessNullToolSchemas.kind(
                of: ["enum": .array([.string("a")])], finiteValues: [.string("a")]) == nil)
            #expect(TypelessNullToolSchemas.kind(
                of: ["enum": .array([.string("a"), .int(1), .null])],
                finiteValues: [.string("a"), .int(1), .null]) == nil)
            #expect(TypelessNullToolSchemas.kind(
                of: ["type": .string("string"), "enum": .array([.string("a"), .null])],
                finiteValues: [.string("a"), .null]) == nil)
            #expect(TypelessNullToolSchemas.kind(
                of: ["items": .object([:]), "enum": .array([.null])], finiteValues: [.null]) == nil)
            #expect(TypelessNullToolSchemas.kind(of: ["description": .string("x")], finiteValues: nil) == nil)
        }
        TypelessNullToolSchemas.$override.withValue(false) {
            #expect(TypelessNullToolSchemas.kind(of: ["const": .null], finiteValues: [.null]) == nil)
        }
    }

    @Test("the switch is exactly 1 and the launchd job forwards it")
    func environment() {
        #expect(TypelessNullToolSchemas.environmentKey == "DARKBLOOM_TOOL_SCHEMA_TYPELESS_NULL")
        #expect(TypelessNullToolSchemas.isEnabled("1"))
        for value in [nil, "", "0", " 1", "1 ", "true", "on", "yes", "TRUE"] as [String?] {
            #expect(!TypelessNullToolSchemas.isEnabled(value), "\(value ?? "nil")")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(TypelessNullToolSchemas.environmentKey))
    }
}
