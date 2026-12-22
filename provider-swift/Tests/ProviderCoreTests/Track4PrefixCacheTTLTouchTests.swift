import Foundation
import Testing

@testable import ProviderCore

/// Track 4 provider cache work: TTL mode parsing, hit recency, TTL sweep
/// selection and eviction/TTL-expiry stats accounting. Pure CPU-only checks;
/// no MLX arrays or Metal fixtures are loaded.
@Suite("Track 4 prefix cache TTL, touch and eviction stats")
struct Track4PrefixCacheTTLTouchTests {
    private static let ttlKey = SSDPrefixCachePolicy.ttlEnvironmentFlag
    private static let modeKey = SSDPrefixCachePolicy.ttlModeEnvironmentFlag

    @Test("the production TTL parser keeps sliding as the default and only shortens the maximum")
    func ttlConfiguration() {
        #expect(Self.modeKey == "DARKBLOOM_SSD_KV_TTL_MODE")
        #expect(Self.ttlKey == "DARKBLOOM_PREFIX_CACHE_SSD_TTL_SECONDS")
        #expect(SSDPrefixCachePolicy.ttlMode(environment: [:]) == .sliding)
        #expect(SSDPrefixCachePolicy.ttlMode(environment: [Self.modeKey: ""]) == .sliding)
        #expect(SSDPrefixCachePolicy.ttlMode(environment: [Self.modeKey: " SLIDING "]) == .sliding)
        #expect(SSDPrefixCachePolicy.ttlMode(environment: [Self.modeKey: "fixed"]) == .fixed)
        for value in ["FIXED", "off", "0", "sliding-ish"] {
            #expect(SSDPrefixCachePolicy.ttlMode(environment: [Self.modeKey: value]) == .fixed, "\(value)")
        }
        #expect(SSDPrefixCachePolicy.TTLMode.sliding.refreshesOnHit)
        #expect(!SSDPrefixCachePolicy.TTLMode.fixed.refreshesOnHit)

        #expect(SSDPrefixCachePolicy.ttlSeconds(environment: [:]) == 1_800)
        #expect(SSDPrefixCachePolicy.ttlSeconds(environment: [Self.ttlKey: "120"]) == 120)
        for value in ["0", "-5", "1801", "abc", ""] {
            #expect(SSDPrefixCachePolicy.ttlSeconds(environment: [Self.ttlKey: value]) == 1_800, "\(value)")
        }
    }

    @Test("a hit refreshes index recency only under the sliding TTL")
    func hitRefreshByMode() {
        let tag = Data(repeating: 0xAB, count: 16)
        let writtenAt: Int64 = 10_000
        let hitAt: Int64 = 10_005
        let ttl: Int64 = 10

        for mode in [SSDPrefixCachePolicy.TTLMode.sliding, .fixed] {
            let index = SSDBlockIndex()
            index.insert(tag16: tag, fileBytes: 512, lastAccess: writtenAt)
            #expect(index.longestFreshRun(tags16: [tag], now: hitAt, ttlSeconds: ttl) == 1)

            // The production hit path touches index recency only when the mode
            // refreshes on hit (`SSDPrefixCache.donate` checks this property).
            if mode.refreshesOnHit {
                index.touch(tags16: [tag], now: hitAt)
            }

            #expect(index.lastAccess(tag16: tag) == (mode.refreshesOnHit ? hitAt : writtenAt), "\(mode)")
            let afterWriteTTL = writtenAt + ttl + 1
            let fresh = mode.refreshesOnHit
            #expect(
                index.longestFreshRun(tags16: [tag], now: afterWriteTTL, ttlSeconds: ttl)
                    == (fresh ? 1 : 0), "\(mode)")
            #expect(
                index.freshFileBytes(tag16: tag, now: afterWriteTTL, ttlSeconds: ttl)
                    == (fresh ? 512 : nil), "\(mode)")
            // Both modes expire at the configured TTL past the last accepted hit.
            let afterLastHitTTL = (fresh ? hitAt : writtenAt) + ttl
            #expect(index.longestFreshRun(tags16: [tag], now: afterLastHitTTL, ttlSeconds: ttl) == 0)
        }
    }

    @Test("the TTL sweep selects only entries past the configured TTL")
    func sweepSelectsExpiredOnly() {
        let index = SSDBlockIndex()
        let expired = Data(repeating: 0x01, count: 16)
        let fresh = Data(repeating: 0x02, count: 16)
        let touched = Data(repeating: 0x03, count: 16)
        index.insert(tag16: expired, fileBytes: 10, lastAccess: 1_000)
        index.insert(tag16: fresh, fileBytes: 20, lastAccess: 1_005)
        index.insert(tag16: touched, fileBytes: 30, lastAccess: 1_000)
        index.touch(tags16: [touched], now: 1_004)

        let due = Set(index.expired(now: 1_010, ttlSeconds: 10))
        #expect(due == Set([expired]))
        #expect(index.expired(now: 1_010, ttlSeconds: 0).isEmpty)
        for tag in due {
            index.remove(tag16: tag)
        }
        #expect(index.count == 2)
        #expect(index.longestFreshRun(tags16: [fresh, touched], now: 1_010, ttlSeconds: 10) == 2)
        #expect(index.longestFreshRun(tags16: [expired, fresh], now: 1_010, ttlSeconds: 10) == 0)
    }

    @Test("eviction and TTL-expiry counters accumulate in the production stats box")
    func evictionStats() {
        let box = SSDPrefixCacheStatsBox()
        #expect(box.snapshot() == SSDPrefixCacheStats())
        box.add(evictions: 2, ttlExpired: 5)
        box.add(blocksWritten: 3, bytesWritten: 900)
        box.add(evictions: 1, ttlExpired: 1)
        let snapshot = box.snapshot()
        #expect(snapshot.evictions == 3)
        #expect(snapshot.ttlExpired == 6)
        #expect(snapshot.blocksWritten == 3)
        #expect(snapshot.bytesWritten == 900)
        #expect(snapshot.stagedBytesInUse == 0)
    }
}
