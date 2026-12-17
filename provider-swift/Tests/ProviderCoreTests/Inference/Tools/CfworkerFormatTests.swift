// Copyright © 2026 Eigen Labs.

import Foundation
import Testing

@testable import ProviderCore

/// `CfworkerFormat` is `@cfworker/json-schema`'s `src/format.ts` (OpenRouter's
/// tool-call validator) ported line for line (TESTAUDIT D7-S3, D7-L3). Every
/// expected verdict below is format.ts's own, evaluated in JavaScriptCore;
/// each group cites the lines it exercises. Off Mac A the port matched
/// format.ts on 707,000 seeded and mutated inputs across all its formats.
@Suite("Tool arguments: string formats exactly as OpenRouter's validator")
struct CfworkerFormatTests {
    static let cases: [(format: String, value: String, valid: Bool)] = [
        // format.ts lines 3-4, 88-115
        ("date", "2024-02-29", true),
        ("date", "2023-02-29", false),
        ("date", "2024-04-31", false),
        ("date", "2024-13-01", false),
        ("date", "2024-01-01\u{A}", false),
        ("date", "\u{968}\u{966}\u{968}\u{96C}-12-03", false),
        ("date", "12/03/2026", false),
        // format.ts lines 5, 70, 117-154
        ("time", "17:10:13Z", true),
        ("time", "17:10:13", false),
        ("time", "17:10:13.5+05:30", true),
        ("time", "17:10:13+0530", false),
        ("time", "23:59:60Z", true),
        ("time", "12:59:60Z", false),
        ("time", "24:00:00Z", false),
        ("time", "5pm", false),
        // format.ts lines 156-167 (with 93-154)
        ("date-time", "2026-12-03T17:10:13Z", true),
        ("date-time", "2026-12-03t17:10:13.123+05:30", true),
        ("date-time", "2026-12-03 17:10:13+0530", false),
        ("date-time", "2026-12-03 17:10:13+05:30", true),
        ("date-time", "2026-12-03", false),
        ("date-time", "2026-12-03T17:10Z", false),
        ("date-time", "2024-01-01\u{FEFF}12:00:00Z", true),
        ("date-time", "2024-01-01\u{85}12:00:00Z", false),
        ("date-time", "tomorrow at 5", false),
        // format.ts lines 58-62
        ("duration", "P1Y2M3DT4H5M6S", true),
        ("duration", "P1W", true),
        ("duration", "PT", false),
        ("duration", "P1Y1D", false),
        ("duration", "PT1H1S", false),
        ("duration", "P1W2D", false),
        // format.ts lines 24-49 (with 6-7, 52-56)
        ("email", "a.b+c@example.co.uk", true),
        ("email", "\"a b\"@example.com", true),
        ("email", "a@[127.0.0.1]", true),
        ("email", "a@[IPv6:2001:db8::1]", true),
        ("email", "a..b@example.com", false),
        ("email", ".a@example.com", false),
        ("email", "bob at example", false),
        ("email", "a@-example.com", false),
        // format.ts lines 6-7
        ("hostname", "example.com", true),
        ("hostname", "-bad.example", false),
        ("hostname", "a.b.", false),
        ("hostname", "xn--d1acufc.xn--p1ai", true),
        // format.ts lines 52-53
        ("ipv4", "192.168.0.1", true),
        ("ipv4", "01.2.3.4", true),
        ("ipv4", "256.1.1.1", false),
        ("ipv4", "1.2.3", false),
        // format.ts lines 55-56
        ("ipv6", "::1", true),
        ("ipv6", "1:2:3:4:5:6:7:8", true),
        ("ipv6", "1::2::3", false),
        ("ipv6", "::ffff:1.2.3.4", true),
        ("ipv6", "::ffff:01.2.3.4", false),
        ("ipv6", "1:2:3:4:5:6:7:8:9", false),
        // format.ts lines 169-176
        ("uri", "https://example.com/a?b=c", true),
        ("uri", "mailto:x@y", true),
        ("uri", "example.com", false),
        ("uri", "example.com/path", false),
        ("uri", "http://exa mple.com", false),
        ("uri", "http://[::1]:8080/", true),
        ("uri", "x:", false),
        // format.ts lines 8-9
        ("uri-reference", "/a/b?c#d", true),
        ("uri-reference", "", true),
        ("uri-reference", "//host/p", true),
        ("uri-reference", "a b", false),
        ("uri-reference", "http://h/\"q\"", true),
        // format.ts lines 10-12
        ("uri-template", "http://example.com/{id}", true),
        ("uri-template", "{?a,b*,c:3}", true),
        ("uri-template", "{}", false),
        ("uri-template", "{a:0}", false),
        // format.ts lines 13-16
        ("url", "https://example.com:8080/p?q", true),
        ("url", "http://10.0.0.1", false),
        ("url", "http://223.255.255.254", true),
        ("url", "http://localhost", false),
        ("url", "http://a@b@c.com", true),
        ("url", "http://\u{4F8B}\u{5B50}.\u{6D4B}\u{8BD5}", true),
        ("url", "http\u{17F}://example.com", true),
        // format.ts lines 17
        ("uuid", "123e4567-e89b-12d3-a456-426614174000", true),
        ("uuid", "123E4567-E89B-12D3-A456-426614174000", true),
        ("uuid", "urn:uuid:123e4567-e89b-12d3-a456-426614174000", false),
        ("uuid", "123e4567", false),
        // format.ts lines 18
        ("json-pointer", "", true),
        ("json-pointer", "/a~0b~1c", true),
        ("json-pointer", "/a~2", false),
        ("json-pointer", "a/b", false),
        // format.ts lines 19-20
        ("json-pointer-uri-fragment", "#/a%20b", true),
        ("json-pointer-uri-fragment", "#/a b", false),
        // format.ts lines 21-22
        ("relative-json-pointer", "1#", true),
        ("relative-json-pointer", "0/a", true),
        ("relative-json-pointer", "01", false),
    ]

    @Test func everyFormatAgreesWithFormatTS() {
        for (format, value, valid) in Self.cases {
            #expect(CfworkerFormat.satisfied(value, format: format) == valid, "\(format) \(value.debugDescription)")
        }
    }

    /// format.ts lines 81 and 178-187: `regex` compiles the value as a
    /// JavaScript `u` regex, not ported, so not asserted; nor is a format
    /// outside the table, nor a value past the check's 4 KiB bound.
    @Test func whatIsNotAsserted() {
        #expect(CfworkerFormat.satisfied("[a-z]+", format: "regex") == nil)
        #expect(CfworkerFormat.satisfied("red", format: "color") == nil)
        #expect(ToolConstraintValidation.formatAssertionSatisfied("2024-01-01", format: "date") == true)
        let huge = String(repeating: "a", count: 5 * 1024)
        #expect(ToolConstraintValidation.formatAssertionSatisfied(huge, format: "date") == nil)
    }

    /// The `url` check stays linear where dperini's expression backtracks.
    @Test func aLongURLIsJudgedQuickly() {
        let long = "http://" + String(repeating: "a-", count: 1_500) + "!"
        let clock = ContinuousClock()
        let elapsed = clock.measure { _ = CfworkerFormat.satisfied(long, format: "url") }
        #expect(CfworkerFormat.satisfied(long, format: "url") == false)
        #expect(elapsed < .seconds(1), "\(elapsed)")
    }
}
