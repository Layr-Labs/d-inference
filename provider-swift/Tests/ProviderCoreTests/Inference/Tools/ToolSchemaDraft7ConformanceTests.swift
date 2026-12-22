// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// The post-generation schema checks against OpenRouter's validator,
/// `@cfworker/json-schema` (Auto Exacto's SchemaMismatch, structured outputs).
/// It runs Draft 7: strings compare by code point, `pattern` is
/// `new RegExp(pattern, "u").test(value)`, `format` is asserted by default,
/// `multipleOf` is exact decimal, and nothing beside a `$ref` is read. Each
/// case carries cfworker's verdict, derived from its `validate.ts` and
/// `format.ts`; QUAL's `exacto_validator` agrees on every case it can judge.
///
/// Two checks are compared. `broad` is `satisfies(_:jsonSchema:)`, the check
/// for a `strict` tool under `auto`, a forced call served widened or
/// uncompiled, and GLM-5 answers. `compiled` is the subset a constrained
/// `json_schema` answer is checked against. Both read the text through
/// `JSONDecoder`, as `JSONAnswerFormat.validate` does, and a text it refuses
/// fails.
///
/// A divergence stays a known issue while it reproduces. A stricter one
/// refuses a call or answer OpenRouter accepts, which is an error. A looser
/// one passes a value OpenRouter counts as a schema mismatch.
@Suite("Tool schemas: Draft-7 verdicts as OpenRouter's validator")
struct ToolSchemaDraft7ConformanceTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let id: String
        let schema: String
        let value: String
        let openRouter: Bool

        init(_ id: String, _ schema: String, _ value: String, openRouter: Bool) {
            self.id = id
            self.schema = schema
            self.value = value
            self.openRouter = openRouter
        }

        var testDescription: String { id }
    }

    static func json(_ text: String) -> MLXLMCommon.JSONValue? {
        try? JSONDecoder().decode(MLXLMCommon.JSONValue.self, from: Data(text.utf8))
    }

    static func broad(_ testCase: Case, formats: Bool = false) throws -> Bool {
        let schema = try #require(json(testCase.schema), "\(testCase.id): schema")
        guard let value = json(testCase.value) else { return false }
        return ToolConstraintValidation.$checksFormats.withValue(formats) {
            ToolConstraintValidation.satisfies(value, jsonSchema: schema)
        }
    }

    /// Nil when the schema is outside the compiled subset.
    static func compiled(_ testCase: Case) throws -> Bool? {
        let raw = try #require(json(testCase.schema), "\(testCase.id): schema")
        guard let schema = try? ToolConstraintSchemaCompiler.compileResponseSchema(raw) else { return nil }
        guard let value = json(testCase.value) else { return false }
        return ToolConstraintValidation.satisfies(value, schema: schema)
    }

    static let compiledDivergent = Set((compiledCanonicalEquivalence + compiledBigIntegers).map(\.id))

    // MARK: - Agreement

    @Test(arguments: agreeBroad)
    func bothChecksAgree(_ testCase: Case) throws {
        #expect(try Self.broad(testCase) == testCase.openRouter)
        if !Self.compiledDivergent.contains(testCase.id), let compiled = try Self.compiled(testCase) {
            #expect(compiled == testCase.openRouter)
        }
    }

    @Test(arguments: agreeFormatsOn)
    func formatsAgreeWithTheSwitchOn(_ testCase: Case) throws {
        #expect(try Self.broad(testCase, formats: true) == testCase.openRouter)
    }

    // MARK: - Stricter: refuses what OpenRouter accepts

    /// D7-S1, fixed (`DARKBLOOM_TOOL_SCHEMA_TRISTATE`): an assertion the check
    /// cannot decide (a non-literal `pattern`, a `$ref` it could not inline, a
    /// `format` it does not assert) is undecided, not satisfied, so `not`,
    /// `oneOf` and `if` no longer refuse a valid value; local `$ref`s are
    /// inlined first. Switched off, the earlier verdict (a refusal) returns; for a
    /// pattern, only with `DARKBLOOM_TOOL_PATTERN_REGEX` off too, since D7-L1 decides it.
    @Test(arguments: stricterUnderCombinators)
    func anUndecidedAssertionUnderNotOneOfOrIfKeepsAValidValue(_ testCase: Case) throws {
        #expect(try Self.broad(testCase) == testCase.openRouter)
        let off = try ToolConstraintValidation.$schemaTriState.withValue(false) {
            try JSPatternRegex.$override.withValue(false) { try Self.broad(testCase) }
        }
        #expect(!off, "switched off, the earlier refusal")
    }

    @Test(arguments: stricterUnderCombinatorsFormatsOff)
    func anUnassertedFormatUnderNotOrOneOfKeepsAValidValue(_ testCase: Case) throws {
        #expect(try Self.broad(testCase) == testCase.openRouter)
        #expect(try Self.broad(testCase, formats: true) == testCase.openRouter)
        let off = try ToolConstraintValidation.$schemaTriState.withValue(false) { try Self.broad(testCase) }
        #expect(!off, "switched off, the earlier refusal")
    }

    @Test("DARKBLOOM_TOOL_SCHEMA_TRISTATE: on unless 0/false/no/off, and forwarded")
    func theTriStateSwitchParsesAndIsForwarded() {
        let key = ToolConstraintValidation.triStateEnvironmentKey
        #expect(key == "DARKBLOOM_TOOL_SCHEMA_TRISTATE")
        #expect(ToolConstraintValidation.triStateEnabled([:]))
        #expect(ToolConstraintValidation.triStateEnabled([key: "1"]))
        for off in ["0", "false", " OFF ", "no\n"] {
            #expect(!ToolConstraintValidation.triStateEnabled([key: off]), "\(off.debugDescription)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    /// The verdicts behind the Bool: an undecided assertion stays undecided
    /// through `not`, a decided one does not.
    @Test func theVerdictsAreTriState() throws {
        let blank = try #require(Self.json(#"{"type":"string","not":{"pattern":"^\\s*$"}}"#))
        let literal = try #require(Self.json(#"{"type":"string","not":{"pattern":"^abc$"}}"#))
        let lookahead = try #require(Self.json(#"{"type":"string","not":{"pattern":"^(?=\\s)"}}"#))
        #expect(ToolConstraintValidation.jsonSchemaVerdict(.string("hello"), jsonSchema: lookahead) == .undecided)
        let undecidedOff = JSPatternRegex.$override.withValue(false) {
            ToolConstraintValidation.jsonSchemaVerdict(.string("hello"), jsonSchema: blank)
        }
        #expect(undecidedOff == .undecided)
        let decided = JSPatternRegex.$override.withValue(true) {
            ToolConstraintValidation.jsonSchemaVerdict(.string("hello"), jsonSchema: blank)
        }
        #expect(decided == .pass, "D7-L1 decides the class")
        #expect(ToolConstraintValidation.jsonSchemaVerdict(.string("abc"), jsonSchema: literal) == .fail)
        #expect(ToolConstraintValidation.jsonSchemaVerdict(.string("abd"), jsonSchema: literal) == .pass)
        #expect(ToolConstraintValidation.jsonSchemaVerdict(.int(1), jsonSchema: blank) == .fail, "type still decides")
    }

    /// The Qwen route: a `strict` tool whose schema the strict-call grammar
    /// declines (a `pattern` union) is served unconstrained and its calls are
    /// checked (`QwenStrictToolGrammar`). The refusal (`toolNoncompliance`) is
    /// an error when the client does not stream or nothing has left yet. A
    /// call in a started stream leaves as generated while
    /// `DARKBLOOM_STRICT_CALLS_AS_GENERATED` is on (the default); with it off,
    /// the refusal fails the started response.
    @Test func aStrictQwenAutoCallOpenRouterAcceptsIsKept() throws {
        let body = #"{"model":"qwen4","messages":[{"role":"user","content":"Look it up."}],"#
            + #""tools":[{"type":"function","function":{"name":"lookup","strict":true,"parameters":{"#
            + #""type":"object","properties":{"id":{"oneOf":[{"type":"string","pattern":"^[0-9a-f]{8}$"},"#
            + #"{"type":"string","pattern":"^[A-Z]{3}-[0-9]+$"}]}},"required":["id"]}}}]}"#
        let inbound = try ProviderLoop.decodeInboundChatRequest(Data(body.utf8))
        var prepared = try ToolChoicePromptPolicy.prepare(inbound.request, modelType: "qwen4_moe")
        prepared.declaredTools = inbound.extensions.templateControls.declaredTools
        let valid = ToolCall(function: .init(name: "lookup", arguments: ["id": .string("ABC-12")]))
        try ToolConstraintValidation.validate([valid], prepared: prepared)
        // The Qwen4 argument checks (on by default for this model) assert
        // whatever the global switches say: off with them, the earlier refusal.
        var withoutQwenChecks = prepared
        withoutQwenChecks.assertsArgumentFormats = false
        let offRefuses = ToolConstraintValidation.$schemaTriState.withValue(false) {
            (try? ToolConstraintValidation.validate([valid], prepared: withoutQwenChecks)) == nil
        }
        #expect(offRefuses, "switched off, the earlier refusal")
        let wrongType = ToolCall(function: .init(name: "lookup", arguments: ["id": .int(12)]))
        #expect(throws: (any Error).self) { try ToolConstraintValidation.validate([wrongType], prepared: prepared) }
    }

    /// A client that does not stream: nothing leaves before the check, so a
    /// refusal is an error the retry on another Mac repeats. A valid value
    /// under `not` of a pattern the check cannot decide is returned.
    @Test func aValidNonStreamedStrictCallUnderNotPatternIsReturned() throws {
        let body = #"{"model":"qwen4","stream":false,"messages":[{"role":"user","content":"Name it."}],"#
            + #""tools":[{"type":"function","function":{"name":"rename","strict":true,"parameters":{"#
            + #""type":"object","properties":{"name":{"type":"string","not":{"pattern":"^\\s*$"}}},"#
            + #""required":["name"]}}}]}"#
        let inbound = try ProviderLoop.decodeInboundChatRequest(Data(body.utf8))
        var prepared = try ToolChoicePromptPolicy.prepare(inbound.request, modelType: "qwen4_moe")
        prepared.declaredTools = inbound.extensions.templateControls.declaredTools
        let valid = ToolCall(function: .init(name: "rename", arguments: ["name": .string("Ada")]))
        try ToolConstraintValidation.validate([valid], prepared: prepared, responseStarted: false)
        // Both switches off (the pattern undecided, read as satisfied, so `not` refuses): the earlier refusal.
        // The Qwen4 argument checks (on by default for this model) assert whatever the switches say: off too.
        var withoutQwenChecks = prepared
        withoutQwenChecks.assertsArgumentFormats = false
        let offRefuses = ToolConstraintValidation.$schemaTriState.withValue(false) {
            JSPatternRegex.$override.withValue(false) {
                (try? ToolConstraintValidation.validate([valid], prepared: withoutQwenChecks, responseStarted: false)) == nil
            }
        }
        #expect(offRefuses, "switched off, the earlier refusal")
        // The two-valued check with the pattern decided returns the valid call too.
        let decided = ToolConstraintValidation.$schemaTriState.withValue(false) {
            JSPatternRegex.$override.withValue(true) {
                (try? ToolConstraintValidation.validate([valid], prepared: prepared, responseStarted: false)) != nil
            }
        }
        #expect(decided)
        let missing = ToolCall(function: .init(name: "rename", arguments: [:]))
        #expect(throws: (any Error).self, "a decisive failure still refuses") {
            try ToolConstraintValidation.validate([missing], prepared: prepared, responseStarted: false)
        }
    }

    /// `JSON.parse` keeps a lone surrogate escape; `JSONDecoder` refuses the
    /// text (a Swift `String` cannot hold a lone surrogate), so a `json_schema`
    /// answer holding one would be a 422. D7-S2, fixed where it was reachable
    /// (`DARKBLOOM_FLINT_SURROGATE_PAIRS`): Flint's string grammar no longer
    /// writes one, admitting `\uXXXX` exactly as `JSONDecoder` reads it
    /// (`FlintJSONSurrogatePairsTests`). The decoder's own refusal stays, out of
    /// reach under the grammar.
    @Test(arguments: loneSurrogates)
    func aLoneSurrogateEscapeIsNotWrittenByTheGrammar(_ testCase: Case) throws {
        var grammar = try FlintJSONGrammar(schema: nil, forbidding: [], family: "test")
        grammar.pairsSurrogates = true
        var state = FlintJSONState(grammar: grammar)
        let admitted = testCase.value.utf8.allSatisfy { state.consume($0, grammar: grammar) } && state.isComplete(grammar)
        #expect(!admitted, "Flint does not write \(testCase.value)")
        withKnownIssue("D7-S2 (out of reach under the grammar): JSONDecoder refuses a lone surrogate escape") {
            let verdict = try Self.broad(testCase)
            #expect(verdict == testCase.openRouter)
        }
    }

    /// D7-S3, fixed: with `DARKBLOOM_TOOL_ARGUMENT_FORMATS` on, formats are
    /// cfworker's `format.ts` (`CfworkerFormat`), so its valid values pass.
    @Test(arguments: formatsStricterOn)
    func aFormatOpenRouterAcceptsIsAcceptedWithTheSwitchOn(_ testCase: Case) throws {
        #expect(try Self.broad(testCase))
        #expect(try Self.broad(testCase, formats: true) == testCase.openRouter)
    }

    // MARK: - Looser: passes what OpenRouter counts as a mismatch

    /// D7-L1: with `DARKBLOOM_TOOL_PATTERN_REGEX` on, a non-literal pattern is decided as
    /// `new RegExp(pattern, "u").test(value)` (`JSPatternRegex`). Off (the default, as for formats),
    /// only literal patterns are decided, so each of these passes.
    @Test(arguments: looserPatterns)
    func aNonLiteralPatternIsDecidedAsOpenRouterWithTheSwitchOn(_ testCase: Case) throws {
        withKnownIssue("D7-L1: pattern regex off by default") {
            let verdict = try Self.broad(testCase)
            #expect(verdict == testCase.openRouter)
        }
        let on = try JSPatternRegex.$override.withValue(true) { try Self.broad(testCase) }
        #expect(on == testCase.openRouter)
        let off = try JSPatternRegex.$override.withValue(false) { try Self.broad(testCase) }
        #expect(off, "switched off, an undecided pattern does not refuse")
    }

    /// Schema-form `dependencies`, `type` beside `anyOf`/`enum`, and `$ref`
    /// targets.
    @Test(arguments: looserKeywords)
    func aKeywordIsNotAsserted(_ testCase: Case) {
        withKnownIssue("D7-L2: keyword not asserted") {
            let verdict = try Self.broad(testCase)
            #expect(verdict == testCase.openRouter)
        }
    }

    /// D7-L3: with the switch on, cfworker's verdict (`CfworkerFormat`); off
    /// (the default) `format` is not asserted.
    @Test(arguments: formatsLooserEitherWay)
    func aFormatCfworkerRefusesIsRefusedWithTheSwitchOn(_ testCase: Case) throws {
        withKnownIssue("D7-L3: format off by default") {
            let verdict = try Self.broad(testCase)
            #expect(verdict == testCase.openRouter)
        }
        #expect(try Self.broad(testCase, formats: true) == testCase.openRouter)
    }

    @Test(arguments: formatsLooserOff)
    func aFormatCfworkerRefusesPassesWithTheSwitchOff(_ testCase: Case) throws {
        withKnownIssue("D7-L3: format off by default") {
            let verdict = try Self.broad(testCase)
            #expect(verdict == testCase.openRouter)
        }
        #expect(try Self.broad(testCase, formats: true) == testCase.openRouter)
    }

    @Test func compiledPropertyNamesRequireExactSpelling() throws {
        let testCase = try #require(Self.agreeBroad.first { $0.id == "E12" })
        let verdict = try #require(try Self.compiled(testCase))
        #expect(!verdict)
    }

    // MARK: - Out of reach under the grammar (defence in depth)

    /// The compiled subset compares strings with `==` (canonical
    /// equivalence). Flint writes enum spellings and declared keys exactly, so
    /// a constrained answer cannot reach this.
    @Test(arguments: compiledCanonicalEquivalence)
    func theCompiledSubsetComparesStringsByCanonicalEquivalence(_ testCase: Case) throws {
        #expect(try Self.broad(testCase) == testCase.openRouter)
        withKnownIssue("D7-L4: compiled subset uses String ==") {
            let verdict = try Self.compiled(testCase)
            #expect(verdict == testCase.openRouter)
        }
    }

    /// An integer read as a Double at or past 2^53 fails the compiled subset;
    /// cfworker only asks `value % 1 === 0`. Flint writes at most 15 integer
    /// digits.
    @Test(arguments: compiledBigIntegers)
    func theCompiledSubsetRefusesABigInteger(_ testCase: Case) throws {
        #expect(try Self.broad(testCase) == testCase.openRouter)
        withKnownIssue("D7-S4: compiled subset bounds integers by 2^53") {
            let verdict = try Self.compiled(testCase)
            #expect(verdict == testCase.openRouter)
        }
    }

    /// `JSONDecoder` keeps the first of two equal keys and `JSON.parse` the
    /// last. Flint never repeats a declared key.
    @Test(arguments: duplicateKeys)
    func theFirstOfTwoEqualKeysIsRead(_ testCase: Case) {
        withKnownIssue("D7-D1: JSONDecoder keeps the first duplicate key") {
            let verdict = try Self.broad(testCase)
            #expect(verdict == testCase.openRouter)
        }
    }

    // MARK: - By decision

    /// `nullable: true` admits null (OpenAPI), which Draft 7 ignores. cfworker
    /// reads a Draft-4 boolean `exclusiveMinimum`/`exclusiveMaximum` as the
    /// number it coerces to (`0.5 <= true`), and an unknown type name refuses
    /// every value. Not emulated; pinned here.
    @Test(arguments: byDecision)
    func aDeliberateDifferenceStays(_ testCase: Case) throws {
        #expect(try Self.broad(testCase) == !testCase.openRouter)
    }

    // Generated by TESTAUDIT audit/gen_swift.py from audit/corpus.jsonl; `openRouter` is cfworker's verdict.
    static let stricterUnderCombinators: [Case] = [
        Case(#"N01"#, #"{"type": "string", "not": {"pattern": "^\\s*$"}}"#,
             #""hello""#, openRouter: true), // not blank
        Case(#"N03"#, #"{"oneOf": [{"type": "string", "pattern": "^[0-9]+$"}, {"type": "string", "pattern": "^[a-z]+$"}]}"#,
             #""abc""#, openRouter: true), // exactly one branch
        Case(#"N04"#, "{\"definitions\": {\"A\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"a\"}}, \"required\": [\"kind\"]}, \"B\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"b\"}}, \"required\": [\"kind\"]}}, \"type\": \"object\", \"properties\": {\"pet\": {\"oneOf\": [{\"$ref\": \"#/definitions/A\"}, {\"$ref\": \"#/definitions/B\"}]}}}",
             #"{"pet": {"kind": "a"}}"#, openRouter: true), // pydantic-style discriminated union
        Case(#"N05"#, "{\"definitions\": {\"A\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"a\"}}, \"required\": [\"kind\"]}, \"B\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"b\"}}, \"required\": [\"kind\"]}}, \"oneOf\": [{\"$ref\": \"#/definitions/A\"}, {\"$ref\": \"#/definitions/B\"}]}",
             #"{"kind": "a"}"#, openRouter: true), // root oneOf of refs
        Case(#"N06"#, #"{"type": "string", "if": {"pattern": "^[0-9]+$"}, "then": {"maxLength": 3}, "else": {"minLength": 5}}"#,
             #""abcdef""#, openRouter: true), // if false -> else
        Case(#"N07"#, "{\"definitions\": {\"A\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"a\"}}, \"required\": [\"kind\"]}, \"B\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"b\"}}, \"required\": [\"kind\"]}}, \"type\": \"object\", \"properties\": {\"x\": {\"not\": {\"$ref\": \"#/definitions/A\"}}}}",
             #"{"x": {"kind": "b"}}"#, openRouter: true), // not of a ref
        Case(#"N18"#, #"{"type": "object", "properties": {"id": {"oneOf": [{"type": "string", "pattern": "^[0-9a-f]{8}$"}, {"type": "string", "pattern": "^[A-Z]{3}-[0-9]+$"}]}}}"#,
             #"{"id": "ABC-12"}"#, openRouter: true), // realistic id union
    ]
    static let stricterUnderCombinatorsFormatsOff: [Case] = [
        Case(#"N08"#, #"{"type": "string", "not": {"format": "email"}}"#,
             #""plain text""#, openRouter: true), // not email
        Case(#"N09"#, #"{"oneOf": [{"type": "string", "format": "date"}, {"type": "string", "format": "email"}]}"#,
             #""2024-01-01""#, openRouter: true), // date not email
    ]
    static let loneSurrogates: [Case] = [
        Case(#"D01"#, #"{"type": "object", "properties": {"s": {"type": "string"}}}"#,
             #"{"s":"\ud800"}"#, openRouter: true), // JSON.parse keeps a lone surrogate
        Case(#"D02"#, #"{"type": "object", "properties": {"s": {"type": "string", "maxLength": 3}}}"#,
             #"{"s":"a\udc00b"}"#, openRouter: true), // lone low surrogate counts as one
    ]
    static let looserPatterns: [Case] = [
        // Agreed by accident before D7-S1 (the undecided pattern read as satisfied, so `not` refused).
        Case(#"N02"#, #"{"type": "string", "not": {"pattern": "^\\s*$"}}"#,
             #""   ""#, openRouter: false), // blank
        Case(#"P01"#, #"{"type": "string", "pattern": "^\\d{3}$"}"#,
             #""12a""#, openRouter: false), // digits
        Case(#"P02"#, #"{"type": "string", "pattern": "^\\d+$"}"#,
             "\"\u{661}\u{662}\u{663}\"", openRouter: false), // JS \d is ASCII only
        Case(#"P06"#, #"{"type": "string", "pattern": "^\\S+$"}"#,
             #""a b""#, openRouter: false), // \S
        Case(#"P07"#, #"{"type": "string", "pattern": "^.$"}"#,
             "\"\u{2028}\"", openRouter: false), // . excludes U+2028
        Case(#"P09"#, #"{"type": "string", "pattern": "^\\w+$"}"#,
             "\"caf\u{E9}\"", openRouter: false), // JS \w is ASCII only
        Case(#"P11"#, #"{"type": "string", "pattern": "^[0-9]{4}-[0-9]{2}-[0-9]{2}$"}"#,
             #""2024-1-01""#, openRouter: false), // date-like
        Case(#"N10"#, #"{"type": "object", "propertyNames": {"pattern": "^[a-z]+$"}}"#,
             #"{"ABC": 1}"#, openRouter: false), // propertyNames pattern
        Case(#"N12"#, #"{"type": "object", "patternProperties": {"^[0-9]+$": {"type": "integer"}}, "additionalProperties": false}"#,
             #"{"ab": 1}"#, openRouter: false), // key is additional
        Case(#"N13"#, #"{"type": "array", "contains": {"type": "string", "pattern": "^[0-9]+$"}}"#,
             #"["a", "b"]"#, openRouter: false), // no item matches
    ]
    static let looserKeywords: [Case] = [
        Case(#"N14"#, #"{"type": "object", "dependencies": {"a": {"properties": {"b": {"pattern": "^x"}}}}}"#,
             #"{"a": 1, "b": "y"}"#, openRouter: false), // schema dependency, literal pattern
        Case(#"N16"#, #"{"type": "string", "anyOf": [{"minLength": 1}, {"type": "integer"}]}"#,
             #"5"#, openRouter: false), // type is conjunctive with anyOf
        Case(#"N17"#, #"{"type": "string", "enum": ["1", 1]}"#,
             #"1"#, openRouter: false), // type is conjunctive with enum
    ]
    static let formatsLooserEitherWay: [Case] = [
        Case(#"F01"#, #"{"type": "string", "format": "date"}"#,
             #""2024-02-30""#, openRouter: false), // day out of range
        Case(#"F02"#, #"{"type": "string", "format": "date"}"#,
             #""2024-13-01""#, openRouter: false), // month out of range
        Case(#"F03"#, #"{"type": "string", "format": "date"}"#,
             #""2024-01-01\n""#, openRouter: false), // JS $ before trailing newline
        Case(#"F05"#, #"{"type": "string", "format": "uuid"}"#,
             #""urn:uuid:123e4567-e89b-12d3-a456-426614174000""#, openRouter: false), // no urn prefix
        Case(#"F06"#, #"{"type": "string", "format": "time"}"#,
             #""12:00:00+0100""#, openRouter: false), // offset needs a colon
        Case(#"F07"#, #"{"type": "string", "format": "time"}"#,
             #""12:00:00""#, openRouter: false), // full-time needs an offset
        Case(#"F08"#, #"{"type": "string", "format": "date-time"}"#,
             #""2024-01-01T25:00:00Z""#, openRouter: false), // hour > 23
        Case(#"F11"#, #"{"type": "string", "format": "email"}"#,
             #""a..b@example.com""#, openRouter: false), // consecutive dots
        Case(#"F15"#, #"{"type": "string", "format": "hostname"}"#,
             #""-bad.example""#, openRouter: false), // leading hyphen
        Case(#"F16"#, #"{"type": "string", "format": "ipv6"}"#,
             #""1::2::3""#, openRouter: false), // two ::
        Case(#"F18"#, #"{"type": "string", "format": "duration"}"#,
             #""PT""#, openRouter: false), // empty time part
        Case(#"F21"#, #"{"type": "string", "format": "json-pointer"}"#,
             #""a/b""#, openRouter: false), // must start with /
        Case(#"F23"#, #"{"type": "string", "format": "date-time"}"#,
             "\"2024-01-01\u{85}12:00:00Z\"", openRouter: false), // JS \s excludes U+0085
    ]
    static let formatsLooserOff: [Case] = [
        Case(#"F19"#, #"{"type": "string", "format": "uri"}"#,
             #""example.com/path""#, openRouter: false), // no scheme
        Case(#"F20"#, #"{"type": "string", "format": "uri"}"#,
             #""http://exa mple.com""#, openRouter: false), // space
    ]
    static let formatsStricterOn: [Case] = [
        Case(#"F12"#, #"{"type": "string", "format": "email"}"#,
             #""\"a b\"@example.com""#, openRouter: true), // quoted local part
        Case(#"F13"#, #"{"type": "string", "format": "email"}"#,
             #""a@[127.0.0.1]""#, openRouter: true), // IP literal
        Case(#"F14"#, #"{"type": "string", "format": "ipv4"}"#,
             #""01.2.3.4""#, openRouter: true), // cfworker allows a leading zero
        Case(#"F22"#, #"{"type": "string", "format": "date-time"}"#,
             "\"2024-01-01\u{FEFF}12:00:00Z\"", openRouter: true), // JS \s includes U+FEFF
    ]
    static let compiledCanonicalEquivalence: [Case] = [
        Case(#"E01"#, "{\"type\": \"string\", \"enum\": [\"caf\u{E9}\"]}",
             "\"cafe\u{301}\"", openRouter: false), // code-point equality
        Case(#"E02"#, #"{"type": "string", "const": "K"}"#,
             "\"\u{212A}\"", openRouter: false), // Kelvin sign is not K
        Case(#"E13"#, #"{"type": "object", "properties": {"unit": {"type": "string", "enum": ["K", "C"]}}, "required": ["unit"], "additionalProperties": false}"#,
             "{\"unit\": \"\u{212A}\"}", openRouter: false), // Kelvin sign in a compiled enum
    ]
    static let compiledBigIntegers: [Case] = [
        Case(#"T01"#, #"{"type": "integer"}"#,
             #"12345678901234567890"#, openRouter: true), // % 1 === 0
        Case(#"T02"#, #"{"type": "object", "properties": {"n": {"type": "integer"}}, "required": ["n"], "additionalProperties": false}"#,
             #"{"n":12345678901234567890}"#, openRouter: true), // big integer, compiled
    ]
    static let duplicateKeys: [Case] = [
        Case(#"D03"#, #"{"type": "object", "properties": {"a": {"type": "integer"}}}"#,
             #"{"a":"x","a":1}"#, openRouter: true), // JSON.parse: last duplicate wins
        Case(#"D04"#, #"{"type": "object", "properties": {"a": {"type": "integer"}}}"#,
             #"{"a":1,"a":"x"}"#, openRouter: false), // JSON.parse: last duplicate wins
    ]
    static let byDecision: [Case] = [
        Case(#"T04"#, #"{"type": "string", "nullable": true}"#,
             #"null"#, openRouter: false), // Draft 7 ignores nullable
        Case(#"T05"#, #"{"type": "number", "minimum": 0, "exclusiveMinimum": true}"#,
             #"0.5"#, openRouter: false), // cfworker: 0.5 <= true (coerced 1)
        Case(#"T06"#, #"{"type": "number", "maximum": 100, "exclusiveMaximum": false}"#,
             #"50"#, openRouter: false), // cfworker: 50 >= false (coerced 0)
        Case(#"T07"#, #"{"type": "String"}"#,
             #""x""#, openRouter: false), // type names are case-sensitive
    ]
    static let agreeBroad: [Case] = [
        // D7-S1 inlines local `$ref`s, so the target is asserted (was D7-L2).
        Case(#"T12"#, "{\"definitions\": {\"A\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"a\"}}, \"required\": [\"kind\"]}, \"B\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"b\"}}, \"required\": [\"kind\"]}}, \"type\": \"object\", \"properties\": {\"x\": {\"$ref\": \"#/definitions/A\"}}}",
             #"{"x": {"kind": "z"}}"#, openRouter: false), // ref target asserted
        Case(#"P03"#, #"{"type": "string", "pattern": "^[a-z]+$"}"#,
             #""abc""#, openRouter: true), // class
        Case(#"P04"#, #"{"type": "string", "pattern": "^abc$"}"#,
             #""abc\n""#, openRouter: false), // JS $ is end of input only
        Case(#"P05"#, "{\"type\": \"string\", \"pattern\": \"^\u{E9}$\"}",
             "\"e\u{301}\"", openRouter: false), // no normalization
        Case(#"P08"#, #"{"type": "string", "pattern": "^.$"}"#,
             "\"\u{1F600}\"", openRouter: true), // 'u': . is one code point
        Case(#"P10"#, #"{"type": "string", "pattern": "abc"}"#,
             #""xxabcxx""#, openRouter: true), // literal search
        Case(#"N11"#, #"{"type": "object", "patternProperties": {"^[0-9]+$": {"type": "integer"}}, "additionalProperties": false}"#,
             #"{"12": 1}"#, openRouter: true), // key matches patternProperties
        Case(#"N15"#, #"{"oneOf": [{"type": "integer"}, {"type": "number"}]}"#,
             #"1"#, openRouter: false), // both branches match
        Case(#"E01"#, "{\"type\": \"string\", \"enum\": [\"caf\u{E9}\"]}",
             "\"cafe\u{301}\"", openRouter: false), // code-point equality
        Case(#"E02"#, #"{"type": "string", "const": "K"}"#,
             "\"\u{212A}\"", openRouter: false), // Kelvin sign is not K
        Case(#"E03"#, "{\"type\": \"object\", \"required\": [\"\u{E9}\"]}",
             "{\"e\u{301}\": 1}", openRouter: false), // required by code points
        Case(#"E04"#, "{\"type\": \"object\", \"properties\": {\"\u{E9}\": {\"type\": \"integer\"}}, \"additionalProperties\": false}",
             "{\"e\u{301}\": 1}", openRouter: false), // NFD key is additional
        Case(#"E05"#, #"{"type": "string", "maxLength": 1}"#,
             "\"\u{1F600}\"", openRouter: true), // one code point
        Case(#"E06"#, #"{"type": "string", "maxLength": 1}"#,
             "\"e\u{301}\"", openRouter: false), // two code points
        Case(#"E07"#, #"{"enum": [1]}"#,
             #"1.0"#, openRouter: true), // 1 === 1.0
        Case(#"E08"#, #"{"type": "array", "uniqueItems": true}"#,
             #"[1, 1.0]"#, openRouter: false), // 1 === 1.0
        Case(#"E09"#, #"{"type": "array", "uniqueItems": true}"#,
             #"[{"a": 1, "b": 2}, {"b": 2, "a": 1}]"#, openRouter: false), // deep equal, key order
        Case(#"E10"#, #"{"type": "array", "uniqueItems": true}"#,
             "[\"\u{E9}\", \"e\u{301}\"]", openRouter: true), // distinct code points
        Case(#"E11"#, "{\"const\": {\"\u{E9}\": 1}}",
             "{\"e\u{301}\": 1}", openRouter: false), // object keys by code points
        Case(#"E12"#, #"{"type": "object", "properties": {"Key": {"type": "string"}}, "required": ["Key"], "additionalProperties": false}"#,
             "{\"\u{212A}ey\": \"v\"}", openRouter: false), // Kelvin-sign key
        Case(#"E13"#, #"{"type": "object", "properties": {"unit": {"type": "string", "enum": ["K", "C"]}}, "required": ["unit"], "additionalProperties": false}"#,
             "{\"unit\": \"\u{212A}\"}", openRouter: false), // Kelvin sign in a compiled enum
        Case(#"D07"#, #"{"type": "object", "properties": {"s": {"type": "string"}}}"#,
             #"{"s":"\ud83d\ude00"}"#, openRouter: true), // escaped pair
        Case(#"T01"#, #"{"type": "integer"}"#,
             #"12345678901234567890"#, openRouter: true), // % 1 === 0
        Case(#"T02"#, #"{"type": "object", "properties": {"n": {"type": "integer"}}, "required": ["n"], "additionalProperties": false}"#,
             #"{"n":12345678901234567890}"#, openRouter: true), // big integer, compiled
        Case(#"T03"#, #"{"type": "integer"}"#,
             #"1.5"#, openRouter: false), // fraction
        Case(#"T08"#, #"{"type": "number", "multipleOf": 0.01}"#,
             #"19.99"#, openRouter: true), // decimal
        Case(#"T09"#, #"{"type": "number", "multipleOf": 0.1}"#,
             #"0.3"#, openRouter: true), // decimal
        Case(#"T10"#, #"{"type": ["integer", "null"]}"#,
             #"null"#, openRouter: true), // union with null
        Case(#"T11"#, "{\"definitions\": {\"A\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"a\"}}, \"required\": [\"kind\"]}, \"B\": {\"type\": \"object\", \"properties\": {\"kind\": {\"const\": \"b\"}}, \"required\": [\"kind\"]}}, \"type\": \"object\", \"properties\": {\"x\": {\"$ref\": \"#/definitions/A\", \"type\": \"string\"}}}",
             #"{"x": {"kind": "a"}}"#, openRouter: true), // Draft 7: siblings of $ref are ignored
    ]
    static let agreeFormatsOn: [Case] = [
        Case(#"F04"#, #"{"type": "string", "format": "date"}"#,
             #""2024-02-29""#, openRouter: true), // leap day
        Case(#"F09"#, #"{"type": "string", "format": "date-time"}"#,
             #""2024-01-01T12:00:00+05:30""#, openRouter: true), // valid
        Case(#"F10"#, #"{"type": "string", "format": "date-time"}"#,
             #""2024-01-01 12:00:00Z""#, openRouter: true), // space separator
        Case(#"F17"#, #"{"type": "string", "format": "duration"}"#,
             #""P1Y2M""#, openRouter: true), // valid
        Case(#"F24"#, #"{"type": "string", "format": "email"}"#,
             #""user@example.com""#, openRouter: true), // plain
        Case(#"F25"#, #"{"type": "string", "format": "date"}"#,
             #""2024-01-01""#, openRouter: true), // plain
        Case(#"F19"#, #"{"type": "string", "format": "uri"}"#,
             #""example.com/path""#, openRouter: false), // no scheme
        Case(#"F20"#, #"{"type": "string", "format": "uri"}"#,
             #""http://exa mple.com""#, openRouter: false), // space
    ]
}
