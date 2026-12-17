import Darwin
import Foundation
import Testing

@testable import ProviderCore

/// Track 4 SSD write-budget admission: typed denial reasons, bounded metrics,
/// one shared root-wide bucket across stores, and the exact-admission rollback.
@Suite("Track 4 prefix cache SSD write budget", .serialized)
struct Track4PrefixCacheWriteBudgetTests {
    private func root(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("track4-budget-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("admission distinguishes cap exhaustion, contention and unavailable ledger")
    func typedAdmissionOutcomes() throws {
        let dir = root("typed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let budget = try SSDWriteBudget(root: dir)
        let before = SSDWriteAdmissionMetrics.shared.snapshot()

        #expect(budget.admitDetailed(bytes: 60, capBytesPerDay: 100, now: 1_000, consume: true) == .admitted)
        #expect(budget.admitDetailed(bytes: 50, capBytesPerDay: 100, now: 1_000, consume: true) == .budgetExhausted)
        #expect(budget.admitDetailed(bytes: 40, capBytesPerDay: 100, now: 1_000, consume: true) == .admitted)
        #expect(budget.admitDetailed(bytes: 1, capBytesPerDay: 100, now: 1_000, consume: false) == .budgetExhausted)

        // Hold the ledger's exclusive flock on a separate open description.
        let ledger = dir.appendingPathComponent(".write-budget")
        let fd = open(ledger.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        try #require(fd >= 0)
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        defer { flock(fd, LOCK_UN) }
        // Consuming admission must acquire the cross-process flock (whereas
        // advisory checks serve from the in-process stat-verified cache).
        #expect(budget.admitDetailed(bytes: 1, capBytesPerDay: 100, now: 1_000, consume: true) == .contended)

        let after = SSDWriteAdmissionMetrics.shared.snapshot()
        #expect((after[.ledgerCapExhausted] ?? 0) >= (before[.ledgerCapExhausted] ?? 0) + 2)
        #expect((after[.ledgerContended] ?? 0) >= (before[.ledgerContended] ?? 0) + 1)

        try FileManager.default.removeItem(at: ledger)
        #expect(budget.admitDetailed(bytes: 1, capBytesPerDay: 100, now: 1_000, consume: false) == .unavailable)
        let final = SSDWriteAdmissionMetrics.shared.snapshot()
        #expect((final[.ledgerUnavailable] ?? 0) >= (before[.ledgerUnavailable] ?? 0) + 1)
    }

    @Test("root-shared account limits total consumption across two stores and keeps metrics bounded")
    func sharedRootAccount() {
        let dir = root("shared")
        defer {
            SSDWriteSharedBudgetRegistry.shared.resetForTesting()
            try? FileManager.default.removeItem(at: dir)
        }
        let now: Double = 10_000
        let registry = SSDWriteSharedBudgetRegistry.shared
        let first = registry.account(
            root: dir, capBytesPerDay: 100, repeatReserveFraction: 0, writeBudget: nil,
            nowSeconds: { now })
        let second = registry.account(
            root: dir, capBytesPerDay: 100, repeatReserveFraction: 0.1, writeBudget: nil,
            nowSeconds: { now })
        #expect(first === second)

        let before = SSDWriteAdmissionMetrics.shared.snapshot()
        #expect(first.consume(bytes: 80, repeated: true) == .accepted)
        // The second store shares the same root bucket, so only 20 bytes remain.
        #expect(second.consume(bytes: 30, repeated: true) == .rateLimited)
        #expect(second.consume(bytes: 15, repeated: true) == .accepted)
        // Novel share is 90% of the cap (100 - 90 = 10 left after 80+15? prefix
        // reserve is accounted from the start): 5 bytes fit only if the novel
        // bucket has room; 95 total consumed leaves enough total but novel is small.
        let after = SSDWriteAdmissionMetrics.shared.snapshot()
        #expect((after[.admitted] ?? 0) >= (before[.admitted] ?? 0) + 2)
        #expect((after[.tokenBucketExhausted] ?? 0) >= (before[.tokenBucketExhausted] ?? 0) + 1)
    }

    @Test("limiter reports novel-share priority denial and cap rollbacks")
    func limiterDenialReasonsAndFlags() {
        let now: Double = 20_000
        let limiter = SSDWriteRateLimiter(
            capBytesPerDay: 100, repeatReserveFraction: 0.5, writeBudget: nil,
            nowSeconds: { now })
        let before = SSDWriteAdmissionMetrics.shared.snapshot()
        #expect(limiter.consume(bytes: 60, repeated: false) == .priorityLimited)
        #expect(limiter.consume(bytes: 40, repeated: false) == .accepted)
        #expect(limiter.consume(bytes: 70, repeated: true) == .rateLimited)
        let after = SSDWriteAdmissionMetrics.shared.snapshot()
        #expect((after[.priorityLimited] ?? 0) >= (before[.priorityLimited] ?? 0) + 1)
        #expect((after[.tokenBucketExhausted] ?? 0) >= (before[.tokenBucketExhausted] ?? 0) + 1)

        #expect(SSDWriteBudgetDenialReason.allCases.count == 6)
        let prometheus = SSDWriteAdmissionMetrics.shared.prometheusMetrics
        for reason in SSDWriteBudgetDenialReason.allCases {
            #expect(prometheus.contains("reason=\"\(reason.rawValue)\""), "\(reason)")
        }

        let shared = SSDPrefixCachePolicy.sharedWriteBudgetFlag
        #expect(shared == "DARKBLOOM_PREFIX_CACHE_SSD_SHARED_WRITE_BUDGET")
        #expect(!SSDPrefixCachePolicy.sharedWriteBudget(environment: [:]))
        #expect(SSDPrefixCachePolicy.sharedWriteBudget(environment: [shared: "1"]))
        let exact = SSDPrefixCachePolicy.exactBudgetAdmissionFlag
        #expect(exact == "DARKBLOOM_PREFIX_CACHE_SSD_EXACT_BUDGET_ADMISSION")
        // Opt-in only: unset/negative/other values keep parent plaintext admission.
        #expect(!SSDPrefixCachePolicy.exactBudgetAdmission(environment: [:]))
        for value in ["0", "false", "no", "off", "-1"] {
            #expect(!SSDPrefixCachePolicy.exactBudgetAdmission(environment: [exact: value]), "\(value)")
        }
        for value in ["1", "true", "TRUE", "yes", "on"] {
            #expect(SSDPrefixCachePolicy.exactBudgetAdmission(environment: [exact: value]), "\(value)")
        }
        let fullAnchors = SSDPrefixCachePolicy.readyFullAnchorsFlag
        #expect(fullAnchors == "DARKBLOOM_PREFIX_CACHE_READY_FULL_ANCHORS")
        #expect(!SSDPrefixCachePolicy.readyFullAnchors(environment: [:]))
        #expect(SSDPrefixCachePolicy.readyFullAnchors(environment: [fullAnchors: "1"]))
        let stageFloor = SSDPrefixCachePolicy.ssdHitStageFloorFlag
        #expect(stageFloor == "DARKBLOOM_PREFIX_CACHE_SSD_HIT_STAGE_FLOOR")
        #expect(!SSDPrefixCachePolicy.ssdHitStageFloor(environment: [:]))
        #expect(SSDPrefixCachePolicy.ssdHitStageFloor(environment: [stageFloor: "1"]))
    }

    @Test("exact budget admission reserves serialized bytes while off reserves plaintext bytes")
    func exactAdmissionChargesSerializedBytes() async throws {
        func sizes(_ fixture: SSDHybridCheckpointTestFixture) throws -> (plaintext: Int, serialized: Int) {
            let envelope = try SSDHybridCheckpointEnvelope(
                manifest: try fixture.manifest(position: 256),
                lookupKeys: SSDLookupKeys(kek: fixture.key),
                maximumPlaintextBytes: 16 << 20)
            let metadata = envelope.metadata(
                tag: Data(repeating: 0xAB, count: 32), identity: fixture.identity,
                createdAt: Int64(Date().timeIntervalSince1970),
                backendLayout: fixture.backendLayout)
            return (envelope.plaintextBytes, try SSDBlockStore.serializedByteCount(metadata: metadata))
        }
        for exact in [false, true] {
            let fitFixture = try SSDHybridCheckpointTestFixture()
            let fit = try sizes(fitFixture)
            #expect(fit.serialized > fit.plaintext)
            let fitOutcomes = PrefixCacheDonationTelemetry()
            let fitCap = Int((Double(fit.serialized) / 0.9).rounded(.up)) + 1024
            let fitStore = try fitFixture.makeStore(
                maxWriteBytesPerDay: fitCap, donationRecorder: fitOutcomes,
                exactBudgetAdmission: exact, writeNowSeconds: { 0 })
            #expect(try await fitFixture.donate(fitStore, receipt: 10) == [256])
            #expect(fitOutcomes.snapshot().contains { $0.outcome == .donated && $0.count == 1 })
            #expect(fitStore.stats().filesWritten == 1)
            await fitStore.closeAndWait()
            fitFixture.remove()

            let tightFixture = try SSDHybridCheckpointTestFixture()
            let tight = try sizes(tightFixture)
            let tightOutcomes = PrefixCacheDonationTelemetry()
            let tightCap = Int((Double(tight.plaintext) / 0.9).rounded(.up))
            #expect(tight.serialized > Int(Double(tightCap) * 0.9))
            let tightStore = try tightFixture.makeStore(
                maxWriteBytesPerDay: tightCap, donationRecorder: tightOutcomes,
                exactBudgetAdmission: exact, writeNowSeconds: { 0 })
            #expect(try await tightFixture.donate(tightStore, receipt: 11).isEmpty)
            #expect(tightOutcomes.snapshot().contains {
                ($0.outcome == .writeRateLimited || $0.outcome == .writePriorityLimited) && $0.count == 1
            })
            #expect(tightStore.stats().filesWritten == 0)
            // On refuses at advisory admission before any writer job exists;
            // off queues the writer, which refuses on the same serialized charge.
            if exact {
                #expect(tightStore.stats().writeMilliseconds == 0)
            } else {
                #expect(tightStore.stats().writeMilliseconds > 0)
            }
            await tightStore.closeAndWait()
            tightFixture.remove()
        }
    }

    @Test("a later ledger or clock identity never reuses an account without it")
    func registryKeyIncludesLedgerAndClock() throws {
        let dir = root("registry-ledger")
        defer {
            SSDWriteSharedBudgetRegistry.shared.resetForTesting()
            try? FileManager.default.removeItem(at: dir)
        }
        let registry = SSDWriteSharedBudgetRegistry.shared
        let withoutLedger = registry.account(
            root: dir, capBytesPerDay: 100, repeatReserveFraction: 0, writeBudget: nil,
            nowSeconds: { 1_000 }, clockID: "clock-a")
        let ledger = try SSDWriteBudget(root: dir)
        let withLedger = registry.account(
            root: dir, capBytesPerDay: 100, repeatReserveFraction: 0, writeBudget: ledger,
            nowSeconds: { 1_000 }, clockID: "clock-a")
        #expect(withoutLedger !== withLedger)
        // The real-ledger account is bound to the durable ledger: with the
        // ledger cap already filled, even a fresh full token bucket is denied.
        #expect(ledger.admit(bytes: 100, capBytesPerDay: 100, now: 1_000, consume: true))
        #expect(withLedger.consume(bytes: 1, repeated: true) == .rateLimited)
        let otherClock = registry.account(
            root: dir, capBytesPerDay: 100, repeatReserveFraction: 0, writeBudget: ledger,
            nowSeconds: { 1_000 }, clockID: "clock-b")
        #expect(otherClock !== withLedger)
    }
}
