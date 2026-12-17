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

    private func numericEnum(_ literal: String) -> String {
        #"{"type":"object","properties":{"x":{"type":"number","enum":[\#(literal)]}}}"#
    }

    @Test func numericFallbackChecksOriginalLiteralsAcrossTheBody() {
        for literal in ["9007199254740993.0", "-9007199254740993", "0.123456789012345678", "1e2", "-0.0"] {
            let input = body(numericEnum(literal))
            #expect(normalized(input, passthrough: true) != input, "enum: \(literal)")
            let outside = Data(String(decoding: body(typedSchemas[0]), as: UTF8.self)
                .replacingOccurrences(of: "1.0", with: literal).utf8)
            #expect(normalized(outside, passthrough: true) != outside, "temperature: \(literal)")
        }
        let quoted = body(#"{"type":"object","properties":{},"description":"escaped \" 9007199254740993.0 and 1e400"}"#)
        #expect(normalized(quoted, passthrough: true) == quoted)
        for value in ["1", "1.0", "9007199254740991", "-9007199254740991"] {
            let input = body(numericEnum(value))
            #expect(normalized(input, passthrough: true) == input)
        }
    }

    @Test func differentialAdmissionAndNormalizedRequests() throws {
        var schemas = typedSchemas + repairedSchemas + [
            #"{"type":"object","x-darkbloom-original-boolean-schema":true}"#,
            #"{"type":"object","\u0078-darkbloom-original-boolean-schema":false}"#,
            #"{"type":"object","properties":{"x":{"type":"string","type":"number"}}}"#,
            #"{"type":"object","properties":{"__proto__":{"type":"string","default":"\u0000"}}}"#,
            ##"{"type":"object","properties":{"evil":{"$ref":"#/$defs/evil"}}}"##,
            #"{"type":"object","properties":{"n":{"type":"number","minimum":1e999}}}"#,
            #"{"type":"object","description":""# + String(repeating: "a", count: 4 << 20) + #""}"#,
            "null", "true", "[]", "{", "not-json"]
        let numbers = [
            "9007199254740993.0", "-9007199254740993.0", "9007199254740993", "-9007199254740993",
            "9007199254740991", "9007199254740992", "-9007199254740992", "1e400", "-0.0", "-0", "1.0", "1",
            "1e0", "1E+3", "-1.25e-2", "9.007199254740993e15", "90071992547409930e-1",
            "0.123456789012345678", "1.2345678901234567", "1.0000000000000001", "1e-309", "1e-324", "1e-1000",
            "1.00000000000000000000000000000000000000001", "1234567890123456789012345678901234567890",
            "0.10000000000000001", "3.141592653589793", "0.00000000000000000000012345678901234567",
            "1.1754943508222875e-38",
        ]
        schemas += numbers.map(numericEnum)
        let nodes = [#"{"type":"integer","enum":[0,1,2]}"#, #"{"enum":["é","e\u0301"]}"#,
            #"{"anyOf":[{"type":"string"},{"type":"null"}]}"#, ##"{"$ref":"#/$defs/x"}"##,
            #"{"type":["string","null"]}"#, #"{"oneOf":[true,false]}"#, "false", #"{"type":"boolean"}"#]
        for i in 0..<256 {
            var node = nodes[i % nodes.count]
            for _ in 0..<(i / nodes.count) { node = #"{"type":"array","items":\#(node)}"# }
            schemas.append(#"{"type":"object","properties":{"p\#(i)":\#(node)},"$defs":{"x":{"type":"string"}}}"#)
        }
        for depth in 56...66 {
            schemas.append(String(repeating: #"{"type":"array","items":"#, count: depth) + "{}" + String(repeating: "}", count: depth))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        struct Admission: Equatable {
            let request: Data
            let controls: ChatTemplateControls
            let requested: Bool?
            let top: Int?
            let sampling: EngineV2SamplingOverrides?
            let prefix: SealedPrefixCacheMetadata?
            let policy: RequestCachePolicy
            let blind: SealedBlindBinding.Lookup
            let limit: Int?
        }
        func admitted(_ data: Data, fast: Bool) throws -> Admission? {
            guard !JSONNestingLimit.refuses(data) else { return nil }
            let reserved = fast ? ToolSchemaNormalization.containsReservedMetadata(in: data)
                : ToolSchemaNormalization.containsReservedMetadataStructurally(in: data)
            guard !reserved else { return nil }
            return try ToolSchemaNormalization.$passthroughOverride.withValue(fast) {
                if fast {
                    guard let decoded = try? ProviderLoop.decodeInboundChatRequest(data, nestingAlreadyChecked: true) else { return nil }
                    let ext = decoded.extensions
                    return Admission(request: try encoder.encode(decoded.request), controls: ext.templateControls,
                        requested: ext.logprobsSpec?.requested, top: ext.logprobsSpec?.topLogprobs,
                        sampling: ext.samplingOverrides, prefix: ext.sealedPrefixCache, policy: ext.cachePolicy,
                        blind: ext.blindBinding, limit: ext.maxCompletionTokens)
                }
                guard let request = try? ProviderLoop.decodeOpenAIRequest(data) else { return nil }
                let logprobs = ProviderLoop.extractLogprobsSpec(from: data)
                return Admission(request: try encoder.encode(request), controls: ProviderLoop.extractChatTemplateControls(from: data),
                    requested: logprobs?.requested, top: logprobs?.topLogprobs,
                    sampling: ProviderLoop.extractSamplingOverrides(from: data),
                    prefix: InboundChatExtensions(from: data).sealedPrefixCache,
                    policy: InboundChatExtensions(from: data).cachePolicy,
                    blind: InboundChatExtensions(from: data).blindBinding,
                    limit: InboundChatExtensions(from: data).maxCompletionTokens)
            }
        }
        var accepted = 0
        for (index, schema) in schemas.enumerated() {
            let input = Data(String(decoding: body(schema), as: UTF8.self).replacingOccurrences(
                of: #""temperature": 1.0"#, with: #""temperature":1,"enable_thinking":false,"seed":42,"logprobs":true,"top_logprobs":3"#).utf8)
            let reference = try admitted(input, fast: false)
            let candidate = try admitted(input, fast: true)
            if reference != nil { accepted += 1 }
            #expect(candidate == reference, "schema index \(index)")
        }
        #expect(accepted >= 200 && accepted < schemas.count)
    }

    @Test func typedSchemasKeepTheCallersBytes() {
        for schema in typedSchemas {
            let input = body(schema)
            #expect(normalized(input, passthrough: true) == input, "\(schema)")
        }
    }

    @Test func oneRewrittenSchemaReEncodesTheWholeBody() {
        let mixed = Data((#"{"model":"m","messages":[{"role":"user","content":"hi"}],"tools":[{"type":"function","function":{"name":"f","parameters":"# + typedSchemas[0] + #"}},{"type":"function","function":{"name":"g","parameters":"# + repairedSchemas[0] + "}}]}").utf8)
        let output = normalized(mixed, passthrough: true)
        #expect(output != mixed)
        #expect(!ToolSchemaNormalization.sameJSON(parse(output), parse(mixed)))
    }

    @Test func intrinsicTrackingRetainsTheStructuralPathsNumericGuard() {
        let unsafe = ["9007199254740993.0", "-0.0", "1e2", "0.25"].map { numericEnum($0) }
        for schema in typedSchemas + repairedSchemas + unsafe {
            let input = body(schema)
            let baseline = ToolSchemaNormalization.ensureParameterTypes(in: input)
            let tracked = ToolSchemaNormalization.ensureParameterTypes(in: input, intrinsicTracking: true)
            #expect((baseline == input) == typedSchemas.contains(schema))
            #expect((tracked == input) == (baseline == input))
            #expect(ToolSchemaNormalization.sameJSON(parse(tracked), parse(baseline)))
        }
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

    @Test func switchDefaultsOnAndHonorsKillSwitchWords() {
        #expect(ToolSchemaNormalization.passthroughEnabled)
        for value in [nil, "", "1", "true", "on", "yes", " 1 "] as [String?] {
            #expect(ToolSchemaNormalization.isPassthroughEnabled(value), "\(String(describing: value))")
        }
        for value in ["0", "false", "no", "off", " 0 ", "FALSE", "Off"] as [String?] {
            #expect(!ToolSchemaNormalization.isPassthroughEnabled(value), "\(String(describing: value))")
        }
    }
}
