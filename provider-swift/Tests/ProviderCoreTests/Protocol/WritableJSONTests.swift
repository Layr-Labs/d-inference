import Foundation
import Testing
@testable import ProviderCore

/// `WritableJSON` refuses, as a thrown error, every value Foundation's JSON writer would raise an Objective-C
/// exception for, and writes every other value exactly as `JSONSerialization` does. These tests never hand
/// such a value to the writer itself; `RequestJSONRewriteFixtureTests` runs the provider's rewrites in a child.
@Suite("WritableJSON")
struct WritableJSONTests {
    /// What Foundation's parser makes of `text`.
    private static func parsed(_ text: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    @Test("a negative literal past the double range parses to -infinity, which is refused")
    func parsedNegativeOverflowIsRefused() throws {
        for text in [#"{"minimum":-1e400}"#, #"[-1e999]"#, #"{"a":{"enum":[1,-1.7976931348623159e308]}}"#] {
            let value = try Self.parsed(text)
            #expect(!WritableJSON.isWritable(value), "\(text)")
            #expect(throws: DecodingError.self) { try WritableJSON.data(withJSONObject: value) }
        }
        let fragment = try Self.parsed("-1e400")
        #expect(!WritableJSON.isWritable(fragment, options: [.fragmentsAllowed]))
        #expect(throws: DecodingError.self) {
            try WritableJSON.data(withJSONObject: fragment, options: [.fragmentsAllowed])
        }
    }

    @Test("the refusal is a malformed-body decoding error with a fixed message")
    func refusalIsAMalformedBody() throws {
        do {
            _ = try WritableJSON.data(withJSONObject: ["x": -Double.infinity])
            Issue.record("an infinity was written")
        } catch let DecodingError.dataCorrupted(context) {
            #expect(context.codingPath.isEmpty)
            #expect(context.debugDescription == WritableJSON.refusalMessage)
            #expect(InferenceRefusalReason(chatDecodeFailure: WritableJSON.refusal) == .malformedBody)
        }
    }

    @Test("every other value the writer raises for is refused")
    func otherUnwritableValuesAreRefused() {
        let values: [(String, Any, JSONSerialization.WritingOptions)] = [
            ("NaN", [Double.nan], []),
            ("+infinity", ["x": Double.infinity], []),
            ("decimal NaN", [NSDecimalNumber.notANumber], []),
            ("a date", ["x": Date(timeIntervalSince1970: 0)], []),
            ("a non-string key", [1: "x"] as NSDictionary, []),
            ("a fragment without fragmentsAllowed", "x", []),
            ("a nested infinity", ["a": [["b": [Double.infinity]]]], [.sortedKeys]),
        ]
        for (name, value, options) in values {
            #expect(!WritableJSON.isWritable(value, options: options), "\(name)")
            #expect(throws: DecodingError.self, "\(name)") { try WritableJSON.data(withJSONObject: value, options: options) }
        }
    }

    @Test("finite values, however large, are written as JSONSerialization writes them")
    func finiteValuesAreWrittenUnchanged() throws {
        let texts = [
            #"{"minimum":-1.7976931348623157e308,"maximum":1.7976931348623157e308}"#,
            #"{"a":[1e308,-1e-400,0,-0]}"#,
            #"{"big":100000000000000000000000000000000000000000,"neg":-9223372036854775809,"frac":100000000000000000000.5}"#,
            #"{"s":"﻿key","t":"-1e400"}"#,
        ]
        for text in texts {
            let value = try Self.parsed(text)
            #expect(WritableJSON.isWritable(value), "\(text)")
            for options: JSONSerialization.WritingOptions in [[], [.sortedKeys, .withoutEscapingSlashes]] {
                #expect(try WritableJSON.data(withJSONObject: value, options: options)
                    == JSONSerialization.data(withJSONObject: value, options: options), "\(text)")
            }
        }
        #expect(try WritableJSON.data(withJSONObject: "x", options: [.fragmentsAllowed]) == Data(#""x""#.utf8))
    }
}
