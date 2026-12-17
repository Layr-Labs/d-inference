// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import MLXLMServer
import Testing

@testable import ProviderCore

/// `LogprobFiniteClamp`: -inf, +inf and NaN logprobs are written as -9999.0 on
/// both serialization paths (the SDK's encoder, fed by `sseTokenLogprobs`, and
/// `JSONSerialization`, fed by `jsonObject`), so the JSON stays valid and the
/// process never raises; finite values and the switch off pass unchanged.
@Suite("Logprob finite clamp")
struct LogprobFiniteClampTests {
    static let nonFinite: [Float] = [-.infinity, .infinity, .nan]

    @Test func nonFiniteValuesBecomeTheFloorAndAreCounted() {
        for value in Self.nonFinite {
            let before = LogprobFiniteClamp.clampedCount
            #expect(LogprobFiniteClamp.finite(value, enabled: true) == -9999.0, "\(value)")
            #expect(LogprobFiniteClamp.clampedCount >= before + 1, "\(value)")
        }
    }

    @Test func finiteValuesPassUnchanged() {
        for value: Float in [0, -0.25, -12.5, -9999.0, -100_000] {
            #expect(LogprobFiniteClamp.finite(value, enabled: true) == value)
        }
    }

    @Test func theSwitchOffPassesValuesUnchanged() {
        #expect(LogprobFiniteClamp.finite(-.infinity, enabled: false) == -.infinity)
        #expect(LogprobFiniteClamp.finite(.infinity, enabled: false) == .infinity)
        #expect(LogprobFiniteClamp.finite(.nan, enabled: false).isNaN)
    }

    /// The engine path: entries built by `sseTokenLogprobs` encode with the
    /// SDK's default `JSONEncoder` (which throws on a non-finite Float).
    @Test(arguments: [-Float.infinity, Float.infinity, Float.nan])
    func theEnginePathEncodesValidJSON(value: Float) throws {
        let raw = [CBv2TokenLogprob(token: 7, logprob: value, topLogprobs: [(token: 7, logprob: value), (token: 8, logprob: value)])]
        let entries = EngineV2Translation.sseTokenLogprobs(raw, decodeToken: { "t\($0)" })
        let data = try JSONEncoder().encode(OpenAIChatLogprobs(content: entries))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let first = try #require((object["content"] as? [[String: Any]])?.first)
        #expect((first["logprob"] as? Double) == -9999.0)
        let tops = try #require(first["top_logprobs"] as? [[String: Any]])
        #expect(tops.count == 2)
        #expect(tops.allSatisfy { ($0["logprob"] as? Double) == -9999.0 })
    }

    /// The `JSONSerialization` path: an entry built anywhere else is written
    /// finite by `jsonObject`, so serializing it never raises.
    @Test(arguments: [-Float.infinity, Float.infinity, Float.nan])
    func theSerializationPathWritesValidJSON(value: Float) throws {
        let entry = SSETokenLogprob(
            token: "a", logprob: value, bytes: [97],
            topLogprobs: [.init(token: "a", logprob: value, bytes: [97])])
        let object = entry.jsonObject
        #expect(JSONSerialization.isValidJSONObject(object))
        let data = try JSONSerialization.data(withJSONObject: object)
        let back = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((back["logprob"] as? Double) == -9999.0)
        #expect(((back["top_logprobs"] as? [[String: Any]])?.first?["logprob"] as? Double) == -9999.0)
    }

    @Test func theSwitchIsOnUnlessAnOffWord() {
        for value in [nil, "", "1", "on", "true", "yes"] as [String?] {
            #expect(LogprobFiniteClamp.isEnabled(value), "\(value ?? "nil")")
        }
        for value in ["0", "false", "no", "off", " OFF "] {
            #expect(!LogprobFiniteClamp.isEnabled(value), "\(value)")
        }
        #expect(LogprobFiniteClamp.environmentKey == "DARKBLOOM_LOGPROB_FINITE_CLAMP")
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(LogprobFiniteClamp.environmentKey))
    }
}
