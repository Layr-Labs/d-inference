// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import MLXLMServer
import Testing
@testable import ProviderCore

/// A parameter the compiled subset cannot hold even relaxed is widened node by
/// node (`FlintJSONGrammar.Shape`, `QwenStrictToolSchema.widened`): only the
/// nodes it cannot spell admit more. Every value a schema admits stays
/// admitted (with objects closed to their declared keys); the types, keys,
/// required keys and enums around those nodes stay held.
@Suite("Tool-call argument widening")
struct ToolArgumentWideningTests {
    static let markers = QwenStrictToolGrammar.forbiddenMarkers
    static let family = QwenStrictToolGrammar.profile.family

    static func json(_ text: String) throws -> MLXLMCommon.JSONValue {
        try JSONDecoder().decode(MLXLMCommon.JSONValue.self, from: Data(text.utf8))
    }

    /// The grammar a parameter schema widens to, read as the parser reads it.
    static func grammar(_ schema: String, definitions: [String: MLXLMCommon.JSONValue] = [:]) throws -> FlintJSONGrammar {
        let value = try json(schema)
        let held = QwenStrictToolSchema.widened(value, definitions: definitions,
            conversion: QwenStrictToolSchema.parserConversion(value), forbidding: markers, family: family)
        guard case .json(let grammar)? = held else {
            Issue.record("\(schema) is not held as JSON")
            throw CancellationError()
        }
        return grammar
    }

    /// `text` is one complete value of `grammar`.
    static func admits(_ grammar: FlintJSONGrammar, _ text: String) -> Bool {
        var state = FlintJSONState(grammar: grammar)
        for byte in text.utf8 {
            guard state.consume(byte, grammar: grammar) else { return false }
        }
        return state.isComplete(grammar)
    }

    // MARK: - The rules

    @Test func valueAssertionsAreDroppedAndTypesKept() throws {
        let grammar = try Self.grammar(#"""
            {"type":"object","properties":{
              "code":{"type":"string","pattern":"^[A-Z]{3}$","minLength":3,"maxLength":3},
              "amount":{"type":"number","minimum":0,"multipleOf":0.5},
              "when":{"type":"string","format":"date-time"},
              "tags":{"type":"array","items":{"type":"string"},"maxItems":40,"uniqueItems":true}},
             "required":["code","amount"],"additionalProperties":false}
            """#)
        #expect(Self.admits(grammar, #"{"code": "usd", "amount": -1.25, "tags": ["a", "a"]}"#))
        #expect(Self.admits(grammar, #"{"amount": 2.0, "code": "EUR", "when": "soon"}"#))
        #expect(!Self.admits(grammar, #"{"code": 7, "amount": 1}"#), "a type is held")
        #expect(!Self.admits(grammar, #"{"code": "EUR"}"#), "a required key is held")
        #expect(!Self.admits(grammar, #"{"code": "EUR", "amount": 1, "extra": 1}"#), "an undeclared key is refused")
    }

    /// Keys a JSON string spells without an escape are declared keys: non-ASCII,
    /// dotted, spaced, `$`-prefixed. One that needs an escape opens the object.
    @Test func anyUnescapedKeyIsADeclaredKey() throws {
        let grammar = try Self.grammar(#"""
            {"type":"object","properties":{"名前":{"type":"string"},"geo.lat":{"type":"number"},
              "first name":{"type":"string"},"$ref_id":{"type":"boolean"}},"required":["名前"]}
            """#)
        #expect(Self.admits(grammar, #"{"名前": "Ada", "geo.lat": 1.5, "first name": "A", "$ref_id": true}"#))
        #expect(!Self.admits(grammar, #"{"名前": 5}"#))
        #expect(!Self.admits(grammar, #"{"geo.lat": 1.5}"#), "the required key is held")
        let open = try Self.grammar(#"{"type":"object","properties":{"say \"hi\"":{"type":"string"}}}"#)
        #expect(Self.admits(open, #"{"say \"hi\"": "x", "other": [1]}"#))
    }

    /// `oneOf`/`anyOf` of objects: one object with every branch's keys, each
    /// key at most once, closing only where one branch's required keys are all
    /// present and no other branch's key was used; values in the union of
    /// their branches' schemas.
    @Test func objectBranchesKeepTheirKeySets() throws {
        let grammar = try Self.grammar(#"""
            {"oneOf":[
              {"type":"object","properties":{"kind":{"const":"first"},"a":{"type":"integer"},"b":{"type":"string"}},
               "required":["kind","a"],"additionalProperties":false},
              {"type":"object","properties":{"kind":{"const":"second"},"c":{"type":"boolean"}},
               "required":["kind","c"],"additionalProperties":false}]}
            """#)
        #expect(Self.admits(grammar, #"{"kind": "first", "a": 1, "b": "x"}"#))
        #expect(Self.admits(grammar, #"{"c": true, "kind": "second"}"#))
        #expect(!Self.admits(grammar, #"{"kind": "first", "a": 1, "c": true}"#), "keys of two branches")
        #expect(!Self.admits(grammar, #"{"kind": "first", "b": "x"}"#), "no branch's required keys")
        #expect(!Self.admits(grammar, #"{"kind": "third", "a": 1}"#), "a const outside every branch")
        #expect(!Self.admits(grammar, #"{"kind": "first", "a": "1"}"#), "a value of another type")
    }

    /// A union of other types takes one branch per first byte; `[T, null]`
    /// is `T` or `null`.
    @Test func unionsOfTypesAreHeld() throws {
        let grammar = try Self.grammar(#"""
            {"type":"object","properties":{
              "id":{"anyOf":[{"type":"string"},{"type":"integer"}]},
              "score":{"type":["number","null"]},
              "mode":{"enum":["a","b",1,true,null]}}}
            """#)
        for text in [#"{"id": "x", "score": null, "mode": "a"}"#, #"{"id": 3, "score": 1.5, "mode": 1}"#,
                     #"{"mode": true}"#, #"{"mode": null}"#, #"{"mode": 2.5}"#] {
            #expect(Self.admits(grammar, text), "\(text)")
        }
        for text in [#"{"id": true}"#, #"{"score": "1"}"#, #"{"mode": "c"}"#, #"{"mode": false}"#] {
            #expect(!Self.admits(grammar, text), "\(text)")
        }
    }

    /// Arrays of arrays recurse with their bounds; `allOf` merges objects;
    /// local references resolve.
    @Test func nestingAllOfAndReferencesAreFollowed() throws {
        let grammar = try Self.grammar(#"""
            {"type":"array","items":{"type":"array","items":{"type":"array","items":{"$ref":"#/$defs/Cell"}},
              "minItems":1,"maxItems":2}}
            """#, definitions: ["#/$defs/Cell": try Self.json(#"""
            {"allOf":[{"type":"object","properties":{"x":{"type":"integer"}},"required":["x"]},
                      {"type":"object","properties":{"y":{"type":"string"}},"required":["y"]}]}
            """#)])
        #expect(Self.admits(grammar, #"[[[{"x": 1, "y": "a"}]], [[], []]]"#))
        #expect(!Self.admits(grammar, #"[[{"x": 1, "y": "a"}]]"#), "an object where an array is required")
        #expect(!Self.admits(grammar, #"[[[{"x": 1}]]]"#), "allOf requires both branches' keys")
        #expect(!Self.admits(grammar, #"[[[], [], []]]"#), "maxItems is kept")
        #expect(!Self.admits(grammar, #"[[]]"#), "minItems is kept")
    }

    /// A node nothing describes, or that only a dropped keyword describes,
    /// admits any JSON value, at that node only.
    @Test func undescribedNodesAdmitAnyValueThere() throws {
        let grammar = try Self.grammar(#"""
            {"type":"object","properties":{"meta":{},"n":{"type":"integer"},"x":{"not":{"type":"string"}}},
             "required":["n"]}
            """#)
        #expect(Self.admits(grammar, #"{"n": 1, "meta": {"a": [1, null, "b"]}, "x": "s"}"#))
        #expect(!Self.admits(grammar, #"{"n": "1", "meta": 1}"#))
    }

    // MARK: - QUAL's fuzz

    struct Fixture: Decodable {
        struct Case: Decodable {
            let tool: Int
            let parameter: String
            let admit: [String]
            let refuse: [String]
            let source: [String]
        }
        let tools: [MLXLMCommon.JSONValue]
        let cases: [Case]
    }

    static func fixture() throws -> Fixture {
        let url = try #require(Bundle.module.url(
            forResource: "qual_widening", withExtension: "json", subdirectory: "Fixtures/ToolWidening"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    static func parameters(_ tool: MLXLMCommon.JSONValue) -> [String: MLXLMCommon.JSONValue]? {
        guard case .object(let wrapper) = tool, case .object(let function)? = wrapper["function"],
              case .object(let parameters)? = function["parameters"] else { return nil }
        return parameters
    }

    /// Every structured parameter value a served call wrote that its schema
    /// admits (objects closed to their declared keys) is admitted by the
    /// widened grammar: the widening is a superset.
    @Test func everyValidValueFromTheFuzzStaysAdmitted() throws {
        let fixture = try Self.fixture()
        var checked = 0
        for item in fixture.cases where !item.admit.isEmpty {
            let root = try #require(Self.parameters(fixture.tools[item.tool]))
            guard case .object(let properties)? = root["properties"], let schema = properties[item.parameter] else {
                Issue.record("\(item.parameter) not declared")
                continue
            }
            let conversion = QwenStrictToolSchema.parserConversion(schema)
            guard conversion.kind == .object || conversion.kind == .array else { continue }
            let held = QwenStrictToolSchema.widened(schema, definitions: FlintJSONGrammar.Widening.definitions(of: root),
                conversion: conversion, forbidding: Self.markers, family: Self.family)
            guard case .json(let grammar)? = held else {
                Issue.record("\(item.parameter) is not held")
                continue
            }
            for text in item.admit {
                #expect(Self.admits(grammar, text), "\(item.parameter): \(text)")
                checked += 1
            }
        }
        #expect(checked >= 100)
    }

    /// The values QUAL's served fuzz wrote with the argument grammar on that a
    /// widened grammar holds (a null where an object is required, a missing
    /// required key, keys of no branch, an array for an object, an object for
    /// an array) are refused by the parameter's grammar as the call
    /// constraint builds it; its valid values stay admitted.
    @Test func theFuzzMisshapenValuesAreRefused() throws {
        let fixture = try Self.fixture()
        var refused = 0
        for item in fixture.cases where !item.refuse.isEmpty {
            let tool = fixture.tools[item.tool]
            let body = #"{"model":"EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp","messages":[{"role":"user","content":"hi"}],"#
                + #""tools":["# + String(decoding: try JSONEncoder().encode(tool), as: UTF8.self) + "]}"
            let prepared = try StrictToolFixture.prepared(body, modelType: "qwen4_moe").1
            let rendered = try #require(prepared.argumentTools ?? prepared.tools)
            let schema = try QwenStrictToolSchema(declared: prepared.declaredTools ?? rendered, rendered: rendered,
                                                  forbidding: Self.markers, family: Self.family, lenient: true)
            let parameter = try #require(schema.tools.first?.parameters.first { $0.name == Array(item.parameter.utf8) })
            guard case .json(let grammar) = parameter.value else {
                Issue.record("\(item.source) \(item.parameter) is not held as JSON")
                continue
            }
            for text in item.refuse {
                #expect(!Self.admits(grammar, text), "\(item.source) \(item.parameter): \(text)")
                refused += 1
            }
            for text in item.admit {
                #expect(Self.admits(grammar, text), "\(item.source) \(item.parameter): \(text)")
            }
        }
        #expect(refused == 6)
    }
}
