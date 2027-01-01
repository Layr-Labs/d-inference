import Foundation
@testable import MLXLMCommon
import Testing
@testable import ProviderCore

/// The default daily write limit follows the disk, and a scarce budget goes to
/// checkpoints that are likely to be read again (`DARKBLOOM_PREFIX_CACHE_SSD_WRITE_ORDER`).
@Suite("SSD write limit and order", .serialized)
struct SSDWriteOrderTests {
    private static let gb = 1_000_000_000

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 1_000_000.0
        var now: Double { lock.withLock { value } }
        func advance(hours: Double) { lock.withLock { value += hours * 3_600 } }
    }

    @Test("a quarter of the disk a day, at most 240 GB", arguments: [
        (256, 64), (900, 225), (1_000, 240), (2_000, 240), (16_000, 240),
    ])
    func defaultFollowsTheDisk(disk: Int, limit: Int) {
        #expect(SSDPrefixCachePolicy.defaultMaxWriteBytesPerDay(diskCapacityBytes: disk * Self.gb) == limit * Self.gb)
    }

    @Test("a disk of unknown size gets the most any disk gets")
    func unknownDisk() {
        #expect(SSDPrefixCachePolicy.defaultMaxWriteBytesPerDay(diskCapacityBytes: nil) == 240 * Self.gb)
        #expect(SSDPrefixCachePolicy.defaultMaxWriteBytesPerDay(diskCapacityBytes: 0) == 240 * Self.gb)
    }

    @Test("an owner's saved or environment value stays, 4,000 GB and unlimited included")
    func ownersValuesStay() {
        let key = SSDPrefixCachePolicy.writeCapEnvironmentFlag
        for gb in [0, 120, 4_000] {
            #expect(CacheStorage.dailyWriteBytes(settings: .init(dailyWriteGB: Double(gb)), environment: [:]) == gb * Self.gb)
            #expect(CacheStorage.dailyWriteBytes(settings: .init(), environment: [key: "\(gb)"]) == gb * Self.gb)
            #expect(CacheStorage.dailyWriteBytes(settings: .init(dailyWriteGB: 7), environment: [key: "\(gb)"]) == 7 * Self.gb)
            #expect(CacheStorage.waitingDailyWriteBytes(settings: .init(dailyWriteGB: Double(gb)), environment: [:]) == gb * Self.gb)
            #expect(CacheStorage.waitingDailyWriteBytes(settings: .init(), environment: [key: "\(gb)"]) == gb * Self.gb)
        }
        let fallback = CacheStorage.defaultDailyWriteBytes(root: CacheStorage.defaultRoot)
        for malformed in ["", "-1", "nan", "four"] {
            #expect(CacheStorage.dailyWriteBytes(settings: .init(), environment: [key: malformed]) == 4_000 * Self.gb)
            #expect(CacheStorage.waitingDailyWriteBytes(settings: .init(), environment: [key: malformed]) == fallback)
        }
    }

    @Test("a cluster leader passes on its own choice, never the default for its disk")
    func leaderSendsOnlyChoices() {
        let key = SSDPrefixCachePolicy.writeCapEnvironmentFlag
        #expect(ClusterCacheSettingsSync.leaderChoices(cacheSettings: .init(), environment: [:]).dailyWriteGB == nil)
        #expect(ClusterCacheSettingsSync.leaderChoices(cacheSettings: .init(dailyWriteGB: 300), environment: [:]).dailyWriteGB == 300)
        #expect(ClusterCacheSettingsSync.leaderChoices(cacheSettings: .init(), environment: [key: "0"]).dailyWriteGB == 0)
    }

    private func limits(
        _ held: SSDHeldFiles?, root: URL, _ environment: [String: String] = [:], memoryGiB: UInt64 = 96
    ) throws -> CacheStorage.WriteLimits {
        try CacheStorage.writeLimits(payloadRoot: root, isolated: true, repeatReserveFraction: 0.1, heldFiles: held,
                                     environment: environment, physicalMemoryBytes: memoryGiB << 30)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("write-order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// The limiter a store gets, as the factories build it.
    private func limiter(_ limits: CacheStorage.WriteLimits) -> SSDWriteRateLimiter {
        SSDWriteRateLimiter(capBytesPerDay: limits.bytesPerDay, repeatReserveFraction: 0.1, writeBudget: limits.budget,
                            sharedAccount: limits.waiting, sharedApplies: limits.waitingApplies)
    }

    @Test("without memory to wait in, the limit, its ledger and the order stay those of 0.11.2")
    func ordinaryLimitsWithoutWaiting() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = SSDHeldFiles()
        let limits = try limits(held, root: root)
        #expect(limits.bytesPerDay == 4_000 * Self.gb)
        let limiter = limiter(limits)
        #expect(!limits.waitingApplies())
        // A unique end may spend 90% of 4,000 GB at once, as before.
        #expect(limiter.consume(bytes: 3_500 * Self.gb, repeated: false, priority: .unproven) == .accepted)
        #expect(limiter.consume(bytes: 200 * Self.gb, repeated: false, priority: .unproven) == .priorityLimited)
        #expect(limiter.consume(bytes: 200 * Self.gb, repeated: true, priority: .likely) == .accepted)
        #expect(try SSDWriteBudget(root: root).admit(
            bytes: 200 * Self.gb, capBytesPerDay: 4_000 * Self.gb, now: Date().timeIntervalSince1970, consume: false))
        #expect(try self.limits(nil, root: root).waiting == nil, "with the switch off there is only the old limit")
    }

    @Test("once checkpoints can wait, the disk's limit applies with a fresh ledger, and stops applying with the memory")
    func waitingLimits() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = SSDHeldFiles()
        let limiter = limiter(try limits(held, root: root))
        // 0.11.2 spent the old ledger.
        #expect(limiter.consume(bytes: 3_990 * Self.gb, repeated: true, priority: .proven) == .accepted)
        #expect(limiter.consume(bytes: 20 * Self.gb, repeated: true, priority: .proven) == .rateLimited)
        held.setBudget(16 << 30)
        #expect(limiter.consume(bytes: 5 * Self.gb, repeated: true, priority: .proven) == .accepted)
        let daily = CacheStorage.defaultDailyWriteBytes(root: root)
        #expect(limiter.consume(bytes: daily, repeated: true, priority: .proven) == .rateLimited)
        held.setBudget(0)
        #expect(limiter.consume(bytes: 20 * Self.gb, repeated: true, priority: .proven) == .rateLimited)
        #expect(limiter.consume(bytes: 5 * Self.gb, repeated: true, priority: .proven) == .accepted)
    }

    @Test("a Mac too small to let checkpoints wait gets the disk's limit with the switch, and 0.11.2's without it",
          arguments: [UInt64(16), 64, 95])
    func smallMacs(memoryGiB: UInt64) throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = SSDHeldFiles(), daily = CacheStorage.defaultDailyWriteBytes(root: root)
        let limits = try limits(held, root: root, memoryGiB: memoryGiB)
        #expect(!held.isActive && limits.waitingApplies())
        // A quarter of the day's limit may go at once, but never less than 16 GB: on a small disk that counts.
        let atOnce = max(daily / 4, 16 * Self.gb)
        #expect(limiter(limits).consume(bytes: atOnce / 5 * 4, repeated: true, priority: .proven) == .accepted)
        #expect(limiter(limits).consume(bytes: atOnce / 5 * 2, repeated: true, priority: .proven) == .rateLimited,
                "a second model shares what may go at once")
        let off = try self.limits(nil, root: root, memoryGiB: memoryGiB)
        #expect(off.waiting == nil && off.bytesPerDay == 4_000 * Self.gb)
        #expect(limiter(off).consume(bytes: 3_500 * Self.gb, repeated: false, priority: .unproven) == .accepted)
    }

    @Test("a third model that comes and goes on a 96 GB Mac stays within the disk's limit and its one ledger")
    func aThirdModelKeepsOneLedger() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = SSDHeldFiles(), daily = CacheStorage.defaultDailyWriteBytes(root: root)
        let limiter = limiter(try limits(held, root: root))
        var written = 0
        for headroom in [31, 15, 31, 15, 31] as [UInt64] {
            held.setBudget(SSDHeldFilesPolicy.budgetBytes(
                fleetKVHeadroomBytes: headroom << 30, physicalMemoryBytes: 96 << 30,
                environment: [SSDHeldFilesPolicy.flag: "1", SSDHeldFilesPolicy.smallFlag: "1"]))
            #expect(held.isActive, "the room stays open beside the third model")
            while limiter.consume(bytes: daily / 20, repeated: true, priority: .proven) == .accepted { written += daily / 20 }
        }
        #expect(written > 0 && written <= max(daily / 4, 16 * Self.gb), "all five spells together: no more than may go at once")
        #expect(try SSDWriteBudget(root: root).admit(
            bytes: 4_000 * Self.gb, capBytesPerDay: 4_000 * Self.gb, now: Date().timeIntervalSince1970, consume: false),
            "nothing went into the ledger of the 4,000 GB")
    }

    @Test("an owner's limit stays on a small Mac, unlimited included")
    func ownersLimitOnSmallMacs() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = SSDHeldFiles(), key = SSDPrefixCachePolicy.writeCapEnvironmentFlag
        let own = limiter(try limits(held, root: root, [key: "1000"], memoryGiB: 64))
        #expect(own.consume(bytes: 245 * Self.gb, repeated: true, priority: .proven) == .accepted)
        let unlimited = limiter(try limits(held, root: root, [key: "0"], memoryGiB: 64))
        #expect(unlimited.consume(bytes: 9_000 * Self.gb, repeated: false, priority: .unproven) == .accepted)
    }

    @Test("an owner's limit is one limit with one ledger, waiting or not")
    func ownersLimitIsOneLedger() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let held = SSDHeldFiles()
        let limits = try limits(held, root: root, [SSDPrefixCachePolicy.writeCapEnvironmentFlag: "100"])
        let limiter = limiter(limits)
        #expect(limits.bytesPerDay == 100 * Self.gb)
        #expect(limiter.consume(bytes: 80 * Self.gb, repeated: true, priority: .proven) == .accepted)
        held.setBudget(16 << 30)
        #expect(limiter.consume(bytes: 21 * Self.gb, repeated: true, priority: .proven) == .rateLimited)
        #expect(limiter.consume(bytes: 19 * Self.gb, repeated: true, priority: .proven) == .accepted)
        let unlimited = try self.limits(held, root: root, [SSDPrefixCachePolicy.writeCapEnvironmentFlag: "0"])
        #expect(self.limiter(unlimited).consume(bytes: 9_000 * Self.gb, repeated: false, priority: .unproven) == .accepted)
    }

    private func account(_ clock: Clock, capGB: Int = 1_200) -> SSDWriteRootBudget {
        SSDWriteRootBudget(capBytesPerDay: capGB * Self.gb, repeatReserveFraction: SSDCheckpointDemand.repeatReserveFraction,
            burstFraction: SSDPrefixCachePolicy.writeBurstFraction, ordered: true, writeBudget: nil, nowSeconds: { clock.now })
    }

    private func spend(_ budget: SSDWriteRootBudget, _ priority: SSDWritePriority) -> Int {
        var written = 0
        while budget.consume(bytes: Self.gb, repeated: false, priority: priority) == .accepted { written += 1 }
        return written
    }

    @Test("unique ends stop at two thirds of the bucket, shared prefixes at one third, proven reuse spends it all")
    func levels() {
        let budget = account(Clock())
        #expect(spend(budget, .unproven) == 100)
        #expect(budget.consume(bytes: Self.gb, repeated: false, priority: .unproven) == .priorityLimited)
        #expect(spend(budget, .likely) == 100)
        #expect(spend(budget, .proven) == 100)
        #expect(budget.consume(bytes: Self.gb, repeated: true, priority: .proven) == .rateLimited)
    }

    @Test("when everything asks, proven reuse gets all it wants and the budget lasts the day")
    func provenReuseGoesFirst() {
        let clock = Clock(), budget = account(clock)
        for priority in [SSDWritePriority.unproven, .likely, .proven] { _ = spend(budget, priority) }
        var proven = 0, others = 0
        // Every hour 20 GB of proven reuse and far more of the rest want in; 50 GB refill.
        for _ in 0..<24 {
            clock.advance(hours: 1)
            for _ in 0..<20 where budget.consume(bytes: Self.gb, repeated: false, priority: .proven) == .accepted { proven += 1 }
            others += spend(budget, .unproven) + spend(budget, .likely)
        }
        #expect(proven == 480, "none refused")
        #expect(others > 500 && proven + others <= 1_200)
    }

    @Test("one long conversation's checkpoint fits even a small disk's burst")
    func burstFloor() {
        #expect(SSDWriteRateLimiter.burst(cap: 64e9, fraction: 0.25) == 16e9)
        #expect(SSDWriteRateLimiter.burst(cap: 10e9, fraction: 0.25) == 10e9)
        #expect(SSDWriteRateLimiter.burst(cap: 400e9, fraction: 1) == 400e9)
    }

    @Test("what this Mac saw before and conversations are proven, shared prefixes likely, unique ends unproven")
    func priorities() throws {
        let f = try SSDHybridCheckpointTestFixture()
        defer { f.remove() }
        let store = try f.makeStore()
        defer { store.close() }
        func priority(_ demand: SSDCheckpointDonationDemand?, _ position: Int, seen: Bool = false) -> SSDWritePriority {
            demand.map { store.registerDonationDemand($0, requestID: .init(1)) }
            defer { store.discardDonationDemand(requestID: .init(1)) }
            return store.donationWritePolicy(requestID: .init(1), localRepeat: seen, checkpointPosition: position).priority
        }
        #expect(priority(.init(repeatedPrefixTokens: 256), 512, seen: true) == .proven)
        #expect(priority(.init(repeatedPrefixTokens: 0, expectsFollowUp: true), 512) == .proven)
        #expect(priority(.init(repeatedPrefixTokens: 512), 512) == .likely)
        #expect(priority(nil, 512) == .likely)
        #expect(priority(.init(repeatedPrefixTokens: 256), 512) == .unproven)
    }

    @Test("a store on a spent budget still saves a prompt it sees again, and refuses unique ends")
    func storeFollowsTheOrder() async throws {
        let f = try SSDHybridCheckpointTestFixture(tokenCount: 1_025)
        defer { f.remove() }
        let clock = Clock(), cap = 48 * Self.gb
        let budget = SSDWriteRootBudget(capBytesPerDay: cap, repeatReserveFraction: 0.1,
            burstFraction: SSDPrefixCachePolicy.writeBurstFraction, ordered: true, writeBudget: nil, nowSeconds: { clock.now })
        #expect(budget.consume(bytes: 12 * Self.gb, repeated: true, priority: .proven) == .accepted)
        let store = try f.makeStore(maxWriteBytesPerDay: cap, sharedWriteBudgetAccount: budget)
        defer { store.close() }
        store.registerDonationDemand(.init(repeatedPrefixTokens: 256), requestID: .init(1))
        #expect(try await f.donate(store, receipt: 1, position: 768).isEmpty)
        store.registerDonationDemand(.init(repeatedPrefixTokens: 256), requestID: .init(2))
        #expect(try await f.donate(store, receipt: 2, position: 768) == [768])
        await store.closeAndWait()
    }

    @Test("on by default; an off word restores the earlier order; the switch reaches the installed service")
    func switchWord() {
        let key = SSDPrefixCachePolicy.writeOrderFlag
        #expect(SSDPrefixCachePolicy.writeOrder(environment: [:]))
        #expect(SSDPrefixCachePolicy.burstFraction(environment: [:]) == 0.25)
        for off in ["0", "false", " NO ", "off"] {
            #expect(!SSDPrefixCachePolicy.writeOrder(environment: [key: off]))
            #expect(SSDPrefixCachePolicy.burstFraction(environment: [key: off]) == 1)
        }
        #expect(LaunchAgentForwardingRegistry.providerEnvironment(from: [key: "0"], injected: [])[key] == "0")
    }
}
