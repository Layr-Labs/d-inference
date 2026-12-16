// Copyright © 2026 Eigen Labs.
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// `Qwen4SegmentTokenCache`: the native encoder's long segments reuse their
/// IDs within one prompt-cache scope, exactly, and never across scopes.
@Suite("Qwen4 encoder segment token cache")
struct Qwen4SegmentTokenCacheTests {

    /// One "token" per UTF-8 byte, offset by the permission, counting calls.
    final class Counting: Qwen4SegmentTokenizer, @unchecked Sendable {
        var calls = 0
        func encodeSegment(_ text: String, allowSpecial: Bool) -> [Int] {
            calls += 1
            return text.utf8.map { Int($0) + (allowSpecial ? 1_000 : 0) }
        }
    }

    @Test func repeatsInOneScopeAreReusedExactly() {
        let base = Counting()
        let cache = Qwen4SegmentTokenCache(minimumBytes: 8, capacityBytes: 1 << 20)
        let tokenizer = cache.scoped(base, scope: "tenant-a")
        let long = String(repeating: "record line ", count: 10)
        let first = tokenizer.encodeSegment(long, allowSpecial: false)
        let second = tokenizer.encodeSegment(long, allowSpecial: false)
        #expect(first == second && first == base.encodeSegment(long, allowSpecial: false))
        #expect(base.calls == 2, "the repeat was served from the cache (the third call is the check)")
        // The permission is part of the key.
        #expect(tokenizer.encodeSegment(long, allowSpecial: true) == base.encodeSegment(long, allowSpecial: true))
        #expect(cache.hits == 1 && cache.count == 2)
    }

    @Test func scopesNeverShareAndShortSegmentsAreNotKept() {
        let base = Counting()
        let cache = Qwen4SegmentTokenCache(minimumBytes: 8, capacityBytes: 1 << 20)
        let long = String(repeating: "x", count: 64)
        _ = cache.scoped(base, scope: "a").encodeSegment(long, allowSpecial: false)
        _ = cache.scoped(base, scope: "b").encodeSegment(long, allowSpecial: false)
        #expect(base.calls == 2 && cache.hits == 0, "another scope tokenizes for itself")
        _ = cache.scoped(base, scope: "a").encodeSegment("short", allowSpecial: false)
        _ = cache.scoped(base, scope: "a").encodeSegment("short", allowSpecial: false)
        #expect(base.calls == 4 && cache.count == 2, "segments under the minimum are not kept")
    }

    @Test func capacityEvictsOldestFirstAndReinsertedKeysSurvive() {
        let base = Counting()
        let cache = Qwen4SegmentTokenCache(minimumBytes: 1, capacityBytes: 100)
        let tok = cache.scoped(base, scope: "s")
        let a = String(repeating: "a", count: 40), b = String(repeating: "b", count: 40)
        let c = String(repeating: "c", count: 40)
        _ = tok.encodeSegment(a, allowSpecial: false)
        _ = tok.encodeSegment(b, allowSpecial: false)
        _ = tok.encodeSegment(c, allowSpecial: false)  // 120 > 100: a goes
        #expect(cache.count == 2)
        _ = tok.encodeSegment(a, allowSpecial: false)  // a again: b goes
        let calls = base.calls
        _ = tok.encodeSegment(a, allowSpecial: false)
        _ = tok.encodeSegment(c, allowSpecial: false)
        #expect(base.calls == calls, "a (re-stored) and c are still cached")
        _ = tok.encodeSegment(b, allowSpecial: false)
        #expect(base.calls == calls + 1, "b was evicted")
        // A segment larger than the whole capacity is never kept.
        _ = tok.encodeSegment(String(repeating: "z", count: 200), allowSpecial: false)
        #expect(cache.count <= 3)
    }

    @Test func killSwitchAndForwarding() {
        let key = Qwen4SegmentTokenCache.environmentKey
        #expect(key == "DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE")
        #expect(Qwen4SegmentTokenCache.enabled(environment: [:]))
        #expect(!Qwen4SegmentTokenCache.enabled(environment: [key: "0"]))
        #expect(!Qwen4SegmentTokenCache.enabled(environment: [PrefixCachePolicy.environmentFlag: "0"]))
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(key))
    }

    @Test func lruPromotionKeepsHotSystemPromptAliveOverColdChurn() {
        let base = Counting()
        let cache = Qwen4SegmentTokenCache(minimumBytes: 1, capacityBytes: 100, ttl: nil)
        let tok = cache.scoped(base, scope: "s")
        let system = String(repeating: "S", count: 40)
        let turn1 = String(repeating: "1", count: 40)
        let turn2 = String(repeating: "2", count: 40)
        _ = tok.encodeSegment(system, allowSpecial: false)
        _ = tok.encodeSegment(turn1, allowSpecial: false)
        // Re-using `system` promotes it past `turn1` so `turn2` evicts `turn1`, not `system`.
        _ = tok.encodeSegment(system, allowSpecial: false)
        _ = tok.encodeSegment(turn2, allowSpecial: false)
        let callsBefore = base.calls
        _ = tok.encodeSegment(system, allowSpecial: false)
        _ = tok.encodeSegment(turn2, allowSpecial: false)
        #expect(base.calls == callsBefore, "hot system segment and newest turn remain cached")
        _ = tok.encodeSegment(turn1, allowSpecial: false)
        #expect(base.calls == callsBefore + 1, "cold turn1 was evicted instead of hot system prompt")
    }

    @Test func slidingTTLExpiresIdleSegmentsAndRefreshesOnHit() {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var instant = ContinuousClock.now
            var now: ContinuousClock.Instant { lock.withLock { instant } }
            func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
        }
        let clock = Clock()
        let base = Counting()
        let cache = Qwen4SegmentTokenCache(
            minimumBytes: 1, capacityBytes: 1024, ttl: .seconds(60), now: { clock.now })
        let tok = cache.scoped(base, scope: "s")
        let hot = String(repeating: "H", count: 32)
        let cold = String(repeating: "C", count: 32)

        _ = tok.encodeSegment(hot, allowSpecial: false)
        _ = tok.encodeSegment(cold, allowSpecial: false)
        #expect(base.calls == 2 && cache.count == 2)

        clock.advance(by: .seconds(40))
        _ = tok.encodeSegment(hot, allowSpecial: false)  // refreshes `hot` to t=40
        #expect(base.calls == 2)

        clock.advance(by: .seconds(30))  // t=70: `cold` expired (70 >= 60), `hot` fresh (30 < 60)
        cache.removeExpired()
        #expect(cache.count == 1)
        _ = tok.encodeSegment(hot, allowSpecial: false)
        #expect(base.calls == 2, "hot segment survived via sliding TTL")
        _ = tok.encodeSegment(cold, allowSpecial: false)
        #expect(base.calls == 3, "cold segment expired and had to be re-encoded")
    }

    @Test func encoderOutputIsUnchangedThroughTheCache() throws {
        let messages: [[String: any Sendable]] = [
            ["role": "user", "content": String(repeating: "Record 0001: amber birch cobalt delta. ", count: 20)],
            ["role": "assistant", "content": "Noted."],
            ["role": "user", "content": "Summarize."],
        ]
        let base = Counting()
        let plain = try Qwen4NativeChatEncoding.tokens(
            messages: messages, tools: nil, additionalContext: ["reasoning_effort": "low"], tokenizer: base)
        let cache = Qwen4SegmentTokenCache(minimumBytes: 16, capacityBytes: 1 << 20)
        let first = try Qwen4NativeChatEncoding.tokens(
            messages: messages, tools: nil, additionalContext: ["reasoning_effort": "low"],
            tokenizer: cache.scoped(base, scope: "s"))
        let second = try Qwen4NativeChatEncoding.tokens(
            messages: messages, tools: nil, additionalContext: ["reasoning_effort": "low"],
            tokenizer: cache.scoped(base, scope: "s"))
        #expect(first == plain && second == plain)
        #expect(cache.hits > 0)
    }
}
