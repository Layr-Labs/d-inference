import Foundation
import Testing

@testable import ProviderCore

/// `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH`: a body whose tool schemas the ingress
/// repair leaves the same JSON keeps the caller's bytes; a body it changes is
/// re-encoded as before; either way the JSON the decode reads is the same as
/// with the switch off.
@Suite("Tool schema normalization passthrough")
struct ToolSchemaNormalizationPassthroughTests {
    private func parse(_ data: Data) -> Any {
        (try? JSONSerialization.jsonObject(with: data)) ?? "unparsable"
    }

    private func normalized(_ body: Data, passthrough: Bool) -> Data {
        ToolSchemaNormalization.$passthroughOverride.withValue(passthrough) {
            ToolSchemaNormalization.ensureParameterTypes(in: body)
        }
    }

    private func body(_ parametersJSON: String) -> Data {
        Data((#"{"model":"m","messages":[{"role":"user","content":"hi"}],"temperature": 1.0,"tools":[{"type":"function","function":{"name":"f","parameters":"#
            + parametersJSON + "}}]}").utf8)
    }

    /// Schemas the repair leaves as they are.
    private let typedSchemas: [String] = [
        #"{"type":"object","properties":{"q":{"type":"string"},"n":{"type":"integer","minimum":1}},"required":["q"]}"#,
        #"{"type":"object","properties":{"tags":{"type":"array","items":{"type":"string"}}}}"#,
        #"{"type":"object","properties":{"unit":{"type":"string","enum":["c","f"]}},"additionalProperties":false}"#,
        #"{"type":"object","properties":{"x":{"type":"number","default":1}}}"#,
        #"{}"#,
    ]

    /// Schemas the repair rewrites (a typeless property, positional booleans,
    /// a type list, an empty property schema).
    private let repairedSchemas: [String] = [
        #"{"properties":{"unit":{"enum":["c","f"],"description":"unit"}}}"#,
        #"{"type":"object","properties":{"x":true,"y":false}}"#,
        #"{"type":"object","properties":{"id":{"type":["string","null"]}}}"#,
        #"{"type":"object","properties":{"x":{}}}"#,
    ]

    @Test func typedSchemasKeepTheCallersBytes() {
        for schema in typedSchemas {
            let input = body(schema)
            #expect(normalized(input, passthrough: true) == input, "\(schema)")
        }
    }

    @Test func passthroughStaysOptInUnlessExactlyOne() {
        #expect(!ToolSchemaNormalization.isPassthroughEnabled(nil))
        #expect(!ToolSchemaNormalization.isPassthroughEnabled(""))
        #expect(!ToolSchemaNormalization.isPassthroughEnabled("0"))
        #expect(!ToolSchemaNormalization.isPassthroughEnabled("true"))
        #expect(ToolSchemaNormalization.isPassthroughEnabled("1"))
    }

    @Test func oneRewrittenSchemaReEncodesTheWholeBody() {
        let mixed = Data((#"{"model":"m","messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"f","parameters":"# + typedSchemas[0] + #"}},{"type":"function","function":{"name":"g","parameters":"# + repairedSchemas[0] + "}}]}").utf8)
        let output = normalized(mixed, passthrough: true)
        #expect(output != mixed)
        #expect(!ToolSchemaNormalization.sameJSON(parse(output), parse(mixed)))
    }

    @Test func offReEncodesTypedSchemasAsBefore() {
        // The body's spacing and `1.0` never survive JSONSerialization, so an
        // unchanged result can only be the passthrough.
        let input = body(typedSchemas[0])
        let output = normalized(input, passthrough: false)
        #expect(output != input)
        #expect(ToolSchemaNormalization.sameJSON(parse(output), parse(input)))
    }

    @Test func repairedSchemasAreStillRewritten() {
        for schema in repairedSchemas {
            let input = body(schema)
            let output = normalized(input, passthrough: true)
            #expect(output != input, "\(schema)")
            #expect(!ToolSchemaNormalization.sameJSON(parse(output), parse(input)), "\(schema)")
        }
    }

    @Test func onAndOffGiveTheSameJSON() {
        let others: [Data] = [
            Data(#"{"model":"m","messages":[],"tools":[{"type":"function","function":{"name":"f"}}]}"#.utf8),
            Data(#"{"model":"m","messages":[],"tools":[{"type":"web_search"}]}"#.utf8),
            Data(#"{"model":"m","messages":[],"tools":[]}"#.utf8),
        ]
        for input in (typedSchemas + repairedSchemas).map(body) + others {
            let on = normalized(input, passthrough: true)
            let off = normalized(input, passthrough: false)
            #expect(parse(on) is [String: Any])
            #expect(
                ToolSchemaNormalization.sameJSON(parse(on), parse(off)),
                "\(String(decoding: input, as: UTF8.self))")
        }
    }

    @Test func toolsWithoutSchemasKeepTheCallersBytes() {
        let input = Data(#"{"model":"m", "messages":[],"tools":[{"type":"function","function":{"name":"f"}}]}"#.utf8)
        #expect(normalized(input, passthrough: true) == input)
    }

    @Test func sameJSONTellsBooleansFromNumbers() {
        let trueValue = NSNumber(value: true), one = NSNumber(value: 1)
        #expect(!ToolSchemaNormalization.sameJSON(trueValue, one))
        #expect(!ToolSchemaNormalization.sameJSON(one, trueValue))
        #expect(!ToolSchemaNormalization.sameJSON(["nullable": one], ["nullable": true]))
        #expect(ToolSchemaNormalization.sameJSON(trueValue, true))
        #expect(ToolSchemaNormalization.sameJSON(one, NSNumber(value: 1.0)))
        #expect(!ToolSchemaNormalization.sameJSON(NSNumber(value: false), NSNumber(value: 0)))
    }

    @Test func sameJSONComparesStructure() {
        let mixed: [String: Any] = ["a": [1, "x", NSNull()] as [Any]]
        #expect(ToolSchemaNormalization.sameJSON(mixed, mixed))
        #expect(!ToolSchemaNormalization.sameJSON(["a": [1, 2]], ["a": [2, 1]]))
        #expect(!ToolSchemaNormalization.sameJSON(["a": 1], ["a": 1, "b": 2]))
        #expect(!ToolSchemaNormalization.sameJSON(["a": 1], ["b": 1]))
        #expect(!ToolSchemaNormalization.sameJSON(["a": NSNull()], ["a": "null"]))
        #expect(!ToolSchemaNormalization.sameJSON("1", 1))
        #expect(!ToolSchemaNormalization.sameJSON([String: Any](), [Any]()))
    }

    @Test func switchIsNamedAndForwardedToTheLaunchAgent() {
        #expect(ToolSchemaNormalization.passthroughEnvironmentKey == "DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(ToolSchemaNormalization.passthroughEnvironmentKey))
    }

    @Test func switchReadsExactlyOne() {
        #expect(ToolSchemaNormalization.isPassthroughEnabled("1"))
        for value in [nil, "", "0", "true", "on", " 1", "yes"] as [String?] {
            #expect(!ToolSchemaNormalization.isPassthroughEnabled(value), "\(String(describing: value))")
        }
    }
}
