// Copyright © 2026 Eigen Labs.

import Foundation
import Testing

@testable import ProviderCore

/// A negative integer `seed` is its bit pattern (`SeedAnyInteger`, PM-1), and
/// `max_completion_tokens` is an output limit, the smaller with `max_tokens`
/// (`MaxCompletionTokens`, PM-2). The served paths are in
/// `OpenRouterParameterMatrixTests`.
@Suite("Request fields: any integer seed, max_completion_tokens")
struct RequestFieldCompatibilityTests {
    struct SeedBody: Decodable { let seed: SeedAnyInteger.Value? }
    /// The strict request type's reading of `seed`.
    struct StrictSeedBody: Decodable { let seed: UInt64? }

    static func seed(_ json: String, enabled: Bool = true) -> UInt64? {
        SeedAnyInteger.$override.withValue(enabled) {
            (try? JSONDecoder().decode(SeedBody.self, from: Data(#"{"seed":\#(json)}"#.utf8)))?.seed?.seed
        }
    }

    @Test(arguments: [
        ("-1", UInt64.max), ("-42", UInt64(bitPattern: -42)), ("-9223372036854775808", UInt64(1) << 63),
        ("0", 0), ("42", 42), ("18446744073709551615", UInt64.max),
    ])
    func anIntegerSeedIsRead(json: String, expected: UInt64) {
        let on = Self.seed(json)
        #expect(on == expected)
        // The same seed always gives the same sampler seed.
        let again = Self.seed(json)
        #expect(again == on)
    }

    @Test(arguments: ["-1", "-42", "-9223372036854775808"])
    func switchedOffANegativeSeedIsNotRead(json: String) {
        let off = Self.seed(json, enabled: false)
        #expect(off == nil)
    }

    @Test(arguments: ["-9223372036854775809", "18446744073709551616", "1.5", "-1.5", #""-1""#, "true", "[1]"])
    func aSeedOutsideTheIntegersIsStillRefused(json: String) {
        let value = Self.seed(json)
        #expect(value == nil)
        let repaired = SeedAnyInteger.$override.withValue(true) {
            SeedAnyInteger.repairedSeed(in: Data(#"{"seed":\#(json)}"#.utf8))
        }
        #expect(repaired == nil)
    }

    /// The repair retry rewrites a negative seed so the strict `UInt64` reading
    /// accepts it; switched off, the body keeps its refusal.
    @Test func theRepairRetryRewritesANegativeSeed() throws {
        let body = Data(#"{"model":"m","messages":[{"role":"user","content":"hi"}],"seed":-1}"#.utf8)
        #expect((try? JSONDecoder().decode(StrictSeedBody.self, from: body)) == nil)
        let repaired = try SeedAnyInteger.$override.withValue(true) { try InboundChatNormalization.normalize(body) }
        #expect(try JSONDecoder().decode(StrictSeedBody.self, from: repaired).seed == UInt64.max)
        let kept = try SeedAnyInteger.$override.withValue(false) { try InboundChatNormalization.normalize(body) }
        #expect((try? JSONDecoder().decode(StrictSeedBody.self, from: kept)) == nil)
        // A body without a seed, or with a non-negative one, is left as it was.
        for json in [#"{"model":"m","messages":[]}"#, #"{"model":"m","messages":[],"seed":7}"#] {
            let untouched = SeedAnyInteger.$override.withValue(true) { SeedAnyInteger.repairedSeed(in: Data(json.utf8)) }
            #expect(untouched == nil)
        }
    }

    @Test(arguments: [
        (nil, nil, nil), (100, nil, 100), (nil, 77, 77), (100, 50, 50), (50, 100, 50), (64, 64, 64),
        (100, 0, 100), (100, -5, 100), (nil, 0, nil),
    ] as [(Int?, Int?, Int?)])
    func theSmallerLimitWins(maxTokens: Int?, maxCompletionTokens: Int?, expected: Int?) {
        let limit = MaxCompletionTokens.effectiveLimit(maxTokens: maxTokens, maxCompletionTokens: maxCompletionTokens)
        #expect(limit == expected)
    }

    @Test func theSwitchesAreOnUnlessSetOffAndAreForwarded() {
        for (key, isEnabled) in [
            (SeedAnyInteger.environmentKey, SeedAnyInteger.isEnabled),
            (MaxCompletionTokens.environmentKey, MaxCompletionTokens.isEnabled),
        ] as [(String, ([String: String]) -> Bool)] {
            #expect(isEnabled([:]))
            for off in ["0", "false", " OFF ", "no"] {
                #expect(!isEnabled([key: off]), "\(key)=\(off)")
            }
            #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
        }
        #expect(SeedAnyInteger.environmentKey == "DARKBLOOM_SEED_ANY_INTEGER")
        #expect(MaxCompletionTokens.environmentKey == "DARKBLOOM_MAX_COMPLETION_TOKENS")
    }
}
