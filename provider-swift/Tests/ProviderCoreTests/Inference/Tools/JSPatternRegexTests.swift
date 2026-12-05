// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// JSON Schema `pattern` as OpenRouter's validator decides it, `new RegExp(pattern, "u").test(value)`
/// (`JSPatternRegex`, TESTAUDIT D7-L1). Each row's verdict is V8's (node 24, the engine cfworker runs on);
/// JavaScriptCore gives the same on every row. Nil: V8 throws a `u`-mode syntax error. A pattern outside the
/// subset (lookaround, backreferences, named groups, `\p{...}`) is undecided whatever V8 says.
@Suite("Tool schema patterns: JavaScript u-mode regular expressions")
struct JSPatternRegexTests {
    static let table: [(pattern: String, value: String, v8: Bool?)] = [
        ("^\\d{3}$", "123", true),
        ("^\\d{3}$", "12a", false),
        ("^\\d{3}$", "١٢٣", false),
        ("^\\d{3}$", "1234", false),
        ("^[A-Z]{3}-[0-9]+$", "ABC-12", true),
        ("^[A-Z]{3}-[0-9]+$", "AB-12", false),
        ("^[A-Z]{3}-[0-9]+$", "ABC-", false),
        ("^[A-Z]{3}-[0-9]+$", "abc-12", false),
        ("^[0-9a-f]{8}$", "deadbeef", true),
        ("^[0-9a-f]{8}$", "DEADBEEF", false),
        ("^[0-9a-f]{8}$", "deadbee", false),
        ("^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$", "a.b@c.io", true),
        ("^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$", "a@b", false),
        ("^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$", "a b@c.io", false),
        ("^\\+?[1-9]\\d{1,14}$", "+14155552671", true),
        ("^\\+?[1-9]\\d{1,14}$", "0123", false),
        ("^\\+?[1-9]\\d{1,14}$", "+1", false),
        ("^\\s*$", "", true),
        ("^\\s*$", "   ", true),
        ("^\\s*$", "\u{2028}\u{A0}\u{FEFF}", true),
        ("^\\s*$", " x ", false),
        ("^\\S+$", "abc", true),
        ("^\\S+$", "a b", false),
        ("^\\S+$", "\u{A0}", false),
        ("^\\w+$", "snake_case1", true),
        ("^\\w+$", "café", false),
        ("^\\w+$", "a-b", false),
        ("^.$", "a", true),
        ("^.$", "\u{2028}", false),
        ("^.$", "😀", true),
        ("^.$", "e\u{301}", false),
        ("^.$", "\u{D}", false),
        ("^[^\\s@]+@[^\\s@]+$", "x@y", true),
        ("^[^\\s@]+@[^\\s@]+$", "x @y", false),
        ("\\bcat\\b", "a cat sat", true),
        ("\\bcat\\b", "concatenate", false),
        ("\\bcat\\b", "cat_", false),
        ("\\Bcat", "concat", true),
        ("\\Bcat", "cat", false),
        ("^(?:\\d{4})-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\\d|3[01])$", "2024-02-29", true),
        ("^(?:\\d{4})-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\\d|3[01])$", "2024-13-01", false),
        ("^(?:\\d{4})-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12]\\d|3[01])$", "2024-1-01", false),
        ("^(a+)+$", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", true),
        ("^(a+)+$", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaab", false),
        ("^(?:[a-z]+|[0-9]+)$", "abc", true),
        ("^(?:[a-z]+|[0-9]+)$", "123", true),
        ("^(?:[a-z]+|[0-9]+)$", "a1", false),
        ("colou?r", "color", true),
        ("colou?r", "colour", true),
        ("colou?r", "colr", false),
        ("^[\\u{1F600}-\\u{1F64F}]+$", "😀😃", true),
        ("^[\\u{1F600}-\\u{1F64F}]+$", "😀a", false),
        ("^\\uD83D\\uDE00$", "😀", true),
        ("^\\x41\\u0042\\u{43}$", "ABC", true),
        ("^[\\-\\]]+$", "-]", true),
        ("^[\\-\\]]+$", "-a", false),
        ("^[^]$", "\u{A}", true),
        ("^[^]$", "😀", true),
        ("^[]$", "a", false),
        ("^[]$", "", false),
        ("^a{2,}$", "a", false),
        ("^a{2,}$", "aa", true),
        ("^a{2,}$", "aaaa", true),
        ("^a{0}$", "", true),
        ("^a{0}$", "a", false),
        ("^a*?$", "", true),
        ("^a*?$", "aaa", true),
        ("\\B", "9😀B", true),
        ("\\B", "ab", true),
        ("\\B", "a b", false),
        ("^\\cJ$", "\u{A}", true),
        ("^\\0$", "\u{0}", true),
        ("^[\\b]$", "\u{8}", true),
        ("^\\/$", "/", true),
        ("(?=a)", "a", true),
        ("(?<=a)b", "ab", true),
        ("(a)\\1", "aa", true),
        ("\\p{L}", "a", true),
        ("(?<n>a)", "a", true),
        ("a{", "a", nil),
        ("]", "]", nil),
        ("\\-", "-", nil),
        ("\\e", "e", nil),
        ("[z-a]", "a", nil),
        ("[\\d-z]", "5", nil),
        ("a**", "a", nil),
        ("^*", "a", nil),
        ("\\b+", "a", nil),
        ("(", "(", nil),
        (")", ")", nil),
        ("\\00", "\u{0}", nil),
        ("\\u{110000}", "a", nil),
        ("\\c1", "a", nil),
    ]

    static let outsideTheSubset: Set<String> = ["(?=a)", "(?<=a)b", #"(a)\1"#, #"\p{L}"#, "(?<n>a)"]

    @Test func everyRowIsDecidedAsV8DecidesIt() {
        for row in Self.table {
            let verdict = JSPatternRegex.test(row.pattern, row.value)
            let expected = Self.outsideTheSubset.contains(row.pattern) ? nil : row.v8
            #expect(verdict == expected, "\(row.pattern.debugDescription) on \(row.value.debugDescription)")
        }
    }

    /// V8 and JavaScriptCore also try a start between the two halves of an astral code point: only zero-width
    /// steps can match there.
    @Test func aStartInsideASurrogatePairMatchesOnlyZeroWidthSteps() {
        #expect(JSPatternRegex.test(#"\B"#, "9\u{1F600}B") == true)
        #expect(JSPatternRegex.test(#"\B"#, "9-B") == false)
        #expect(JSPatternRegex.test(#"\B(?:x|)"#, "9\u{1F600}B") == true)
        for pattern in [#"\B."#, #"\B[^]"#, #"\BB"#, #"\b\B"#, #"\B\W"#] {
            #expect(JSPatternRegex.test(pattern, "9\u{1F600}B") == false, "\(pattern)")
        }
    }

    /// Bounded: a pattern past the instruction budget and a check past the step budget are undecided, never slow.
    @Test func theBoundsLeaveAPatternUndecided() {
        #expect(JSPatternRegex.test("a{3000}", "a") == nil)
        #expect(JSPatternRegex.test("(?:a{50}){50}", "a") == nil)
        #expect(JSPatternRegex.test(String(repeating: "(", count: 70) + String(repeating: ")", count: 70), "") == nil)
        let long = String(repeating: "a", count: 16_000)
        #expect(JSPatternRegex.test("^[a-z]+$", long) == true)
        #expect(JSPatternRegex.test("(?:[a-z]|[0-9]){1,400}x", long) == nil, "past maxSteps")
        // The catastrophic-backtracking classic is linear here.
        let clock = ContinuousClock()
        let started = clock.now
        #expect(JSPatternRegex.test("^(a+)+$", String(repeating: "a", count: 4_000) + "b") == false)
        #expect(clock.now - started < .seconds(1))
    }

    @Test func theCheckDecidesNonLiteralPatternsOnlyWithTheSwitchOn() {
        let schema: MLXLMCommon.JSONValue = .object(["type": .string("string"), "pattern": .string(#"^\d{3}$"#)])
        let on = JSPatternRegex.$override.withValue(true) {
            (ToolConstraintValidation.satisfies(.string("123"), jsonSchema: schema),
             ToolConstraintValidation.satisfies(.string("12a"), jsonSchema: schema))
        }
        #expect(on.0 && !on.1)
        let off = JSPatternRegex.$override.withValue(false) {
            ToolConstraintValidation.satisfies(.string("12a"), jsonSchema: schema)
        }
        #expect(off, "switched off, an undecided pattern does not refuse")
    }

    /// Opt-in, as `DARKBLOOM_TOOL_ARGUMENT_FORMATS` is, until QUAL measures it.
    @Test func theSwitchIsOffUnlessSetOnAndIsForwarded() {
        let key = JSPatternRegex.environmentKey
        #expect(key == "DARKBLOOM_TOOL_PATTERN_REGEX")
        #expect(!JSPatternRegex.isEnabled([:]))
        for on in ["1", "true", " ON ", "yes"] {
            #expect(JSPatternRegex.isEnabled([key: on]), "\(on)")
        }
        for off in ["0", "false", "off", "no", "", "2"] {
            #expect(!JSPatternRegex.isEnabled([key: off]), "\(off.debugDescription)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    /// Unset, the check decides only literal patterns, as before L1.
    @Test func byDefaultANonLiteralPatternIsUndecided() {
        let schema: MLXLMCommon.JSONValue = .object(["type": .string("string"), "pattern": .string(#"^\d{3}$"#)])
        let unset = JSPatternRegex.isEnabled([:])
        #expect(!unset)
        let off = JSPatternRegex.$override.withValue(unset) {
            ToolConstraintValidation.satisfies(.string("12a"), jsonSchema: schema)
        }
        #expect(off)
    }
}
