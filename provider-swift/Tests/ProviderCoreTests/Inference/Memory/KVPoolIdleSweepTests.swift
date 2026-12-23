import Foundation
import MLX
import Testing
@testable import MLXLMCommon
@testable import ProviderCore

private let gib: UInt64 = 1024 * 1024 * 1024

/// The proactive sweep keeps busy engines' MLX buffer pool: it flushes on an
/// idle Mac (without reporting device activity) or when the pool crowds out
/// admission headroom, never merely because the pool crossed its threshold.
@Suite("KV pool idle sweep", .serialized)
struct KVPoolIdleSweepTests {

    @Test("window: idle opens, healthy busy headroom closes, crowded headroom is pressure")
    func proactiveWindowPolicy() {
        #expect(KVPoolReclaimer.proactiveWindow(
            idle: true, reclaimableBytes: 3 * gib, remainingBytes: 100 * gib, thresholdBytes: 2 * gib) == .idle)
        // 100 GiB left for admission: a 3 GiB pool is reuse, not pressure.
        #expect(KVPoolReclaimer.proactiveWindow(
            idle: false, reclaimableBytes: 3 * gib, remainingBytes: 100 * gib, thresholdBytes: 2 * gib) == .closed)
        // Remaining headroom below pool + threshold: flush even while serving.
        #expect(KVPoolReclaimer.proactiveWindow(
            idle: false, reclaimableBytes: 3 * gib, remainingBytes: 4 * gib, thresholdBytes: 2 * gib) == .pressure)
        #expect(KVPoolReclaimer.proactiveWindow(
            idle: false, reclaimableBytes: .max, remainingBytes: 100 * gib, thresholdBytes: 2 * gib) == .pressure)
        // Checkpoints waiting in memory leave before admission would refuse.
        #expect(KVPoolReclaimer.proactiveWindow(
            idle: false, reclaimableBytes: 3 * gib, remainingBytes: 4 * gib, releasableBytes: 2 * gib,
            thresholdBytes: 2 * gib) == .closed)
        #expect(KVPoolReclaimer.proactiveWindow(
            idle: false, reclaimableBytes: 3 * gib, remainingBytes: .max, releasableBytes: 2 * gib,
            thresholdBytes: 2 * gib) == .closed)
    }

    @Test("a closed window keeps the pool; the on-pressure reclaim still flushes")
    func closedWindowDefersOnlyTheProactiveSweep() async {
        let spy = SweepSpy(reclaimable: 3 * gib)
        let reclaimer = KVPoolReclaimer(
            clearCache: { spy.record("device") },
            reclaimableBytes: { spy.reclaimable },
            minInterval: .zero,
            proactiveThresholdBytes: 2 * gib,
            sweepWindow: { _ in .closed },
            idleClearCache: { spy.record("idle"); return true })

        #expect(!(await reclaimer.sweep()))
        #expect(await reclaimer.sweepSignalCount == 1)
        #expect(spy.flushes.isEmpty)

        #expect(await reclaimer.reclaimIfNeeded(shortfall: gib))
        #expect(spy.flushes == ["device"])
    }

    @Test("an idle window flushes with the activity-free idle flush")
    func idleWindowUsesIdleFlush() async {
        let spy = SweepSpy(reclaimable: 3 * gib)
        let reclaimer = KVPoolReclaimer(
            clearCache: { spy.record("device") },
            reclaimableBytes: { spy.reclaimable },
            minInterval: .zero,
            proactiveThresholdBytes: 2 * gib,
            sweepWindow: { _ in .idle },
            idleClearCache: { spy.record("idle"); return true })

        #expect(await reclaimer.sweep())
        #expect(spy.flushes == ["idle"])
        #expect(await reclaimer.reclaimCount == 1)
    }

    @Test("a pressure window flushes like the reference sweep and passes the pool size")
    func pressureWindowUsesDeviceFlush() async {
        let spy = SweepSpy(reclaimable: 5 * gib)
        let observed = SweepSpy(reclaimable: 0)
        let reclaimer = KVPoolReclaimer(
            clearCache: { spy.record("device") },
            reclaimableBytes: { spy.reclaimable },
            minInterval: .zero,
            proactiveThresholdBytes: 2 * gib,
            sweepWindow: { pool in
                observed.reclaimable = pool
                return .pressure
            },
            idleClearCache: { spy.record("idle"); return true })

        #expect(await reclaimer.sweep())
        #expect(spy.flushes == ["device"])
        #expect(observed.reclaimable == 5 * gib)
    }

    @Test("shortfall and pressure reclaims ask engines to drop retained KV segments")
    func reclaimsRequestRetainedSegmentRelease() async {
        let spy = SweepSpy(reclaimable: 3 * gib)
        let releases = SweepSpy(reclaimable: 0)
        // 0 keeps the proactive window closed; 1 reports pressure.
        let pressure = SweepSpy(reclaimable: 0)
        let reclaimer = KVPoolReclaimer(
            clearCache: { spy.record("device") },
            reclaimableBytes: { spy.reclaimable },
            minInterval: .zero,
            proactiveThresholdBytes: 2 * gib,
            sweepWindow: { _ in pressure.reclaimable == 0 ? .closed : .pressure },
            idleClearCache: { spy.record("idle"); return true },
            releaseRetained: { releases.record("release") })

        // The cache cannot cover this shortfall; retained backing still goes.
        #expect(!(await reclaimer.reclaimIfNeeded(shortfall: 4 * gib)))
        #expect(releases.flushes.count == 1 && spy.flushes.isEmpty)
        #expect(await reclaimer.reclaimIfNeeded(shortfall: gib))
        #expect(releases.flushes.count == 2 && spy.flushes == ["device"])

        #expect(!(await reclaimer.sweep()))
        #expect(releases.flushes.count == 2)
        pressure.reclaimable = 1
        #expect(await reclaimer.sweep())
        #expect(releases.flushes.count == 3 && spy.flushes == ["device", "device"])
    }

    @Test("the window is not consulted below the threshold")
    func windowIsNotConsultedBelowThreshold() async {
        let spy = SweepSpy(reclaimable: gib)
        let windows = SweepSpy(reclaimable: 0)
        let reclaimer = KVPoolReclaimer(
            clearCache: { spy.record("device") },
            reclaimableBytes: { spy.reclaimable },
            minInterval: .zero,
            proactiveThresholdBytes: 2 * gib,
            sweepWindow: { _ in
                windows.record("window")
                return .idle
            })
        #expect(!(await reclaimer.sweep()))
        #expect(spy.flushes.isEmpty && windows.flushes.isEmpty)
    }

    @Test("whole-Mac idleness requires the full duration with no charge or activity")
    func serviceBudgetIdleDuration() {
        let clock = SweepTestClock()
        let budget = WholeMacServiceBudget(clockNow: { clock.now })
        #expect(!budget.isIdle(for: .seconds(5)))
        clock.advance(.seconds(5))
        #expect(budget.isIdle(for: .seconds(5)))

        #expect(budget.acquire(ownerID: "request", concurrency: 4))
        #expect(!budget.isIdle(for: .zero))
        clock.advance(.seconds(30))
        #expect(!budget.isIdle(for: .seconds(5)))
        budget.release(ownerID: "request")
        #expect(budget.isIdle(for: .zero))
        clock.advance(.seconds(4))
        #expect(!budget.isIdle(for: .seconds(5)))
        clock.advance(.seconds(1))
        #expect(budget.isIdle(for: .seconds(5)))

        let activity = budget.beginUnboundedActivity()
        clock.advance(.seconds(10))
        #expect(!budget.isIdle(for: .seconds(5)))
        activity.finish()
        #expect(!budget.isIdle(for: .seconds(5)))
        clock.advance(.seconds(5))
        #expect(budget.isIdle(for: .seconds(5)))
    }

    @Test("an idle-only operation keeps request admission out until it returns")
    func idleOperationHoldsOffAdmission() async {
        let clock = SweepTestClock()
        let budget = WholeMacServiceBudget(clockNow: { clock.now })
        #expect(!budget.performIfIdle(for: .seconds(5)) { Issue.record("ran before 5 s of idleness") })
        clock.advance(.seconds(5))
        let events = SweepSpy(reclaimable: 0)
        var admission: Task<Void, Never>?
        let ran = budget.performIfIdle(for: .seconds(5)) {
            admission = Task.detached {
                #expect(budget.acquire(ownerID: "request", concurrency: 1))
                events.record("admitted")
            }
            usleep(100_000)
            events.record("idle operation")
        }
        #expect(ran)
        await admission?.value
        #expect(events.flushes == ["idle operation", "admitted"],
                "the request was admitted during the idle-only operation")
        #expect(budget.count == 1)
        #expect(!budget.performIfIdle(for: .zero) { Issue.record("ran while a request is charged") })
        budget.release(ownerID: "request")
    }

    @Test("a declined idle flush records no reclaim and leaves the rate-limit window open")
    func declinedIdleFlushLeavesRateLimitOpen() async {
        let spy = SweepSpy(reclaimable: 3 * gib)
        let reclaimer = KVPoolReclaimer(
            clearCache: { spy.record("device") },
            reclaimableBytes: { spy.reclaimable },
            minInterval: .seconds(3600),
            proactiveThresholdBytes: 2 * gib,
            sweepWindow: { _ in .idle },
            idleClearCache: {
                spy.record("declined")
                return false
            })

        // A request admitted after the window check declined the idle flush.
        #expect(!(await reclaimer.sweep()))
        #expect(await reclaimer.reclaimCount == 0)
        // Its shortfall reclaim still flushes inside the hour-long window.
        #expect(await reclaimer.reclaimIfNeeded(shortfall: gib))
        #expect(spy.flushes == ["declined", "device"])
        #expect(await reclaimer.reclaimCount == 1)
    }

    @Test("a refused engine-owned charge signals the bytes it was short by")
    func engineRefusalSignalsShortfall() throws {
        // Headroom = cap 8 GiB - (active 3 + cache 3) = 2 GiB.
        let ledger = ProcessMemoryLedger(
            policy: .init(epoch: 1, capBytes: 8 * gib, reserveBytes: 0),
            readUsage: { .init(activeBytes: 3 * gib, cacheBytes: 3 * gib, systemAvailableBytes: .max) })
        let signals = SweepSpy(reclaimable: 0)
        let owner = EngineProcessMemoryOwner(ledger: ledger, onRefusal: { signals.reclaimable = $0 })
        try owner.replaceCharge(gib)
        #expect(signals.reclaimable == 0)
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try owner.replaceCharge(4 * gib)
        }
        // The +3 GiB growth exceeded the 1 GiB still unpromised by 2 GiB.
        #expect(signals.reclaimable == 2 * gib)
        #expect(ledger.snapshot().chargedBytes == gib)
    }

    @Test("a refused engine-owned charge in commitment debt also signals that debt")
    func engineRefusalInDebtSignalsWholeDeficit() throws {
        // Headroom = cap 8 GiB - (active 3 GiB + cache).
        let cache = SweepSpy(reclaimable: 3 * gib)
        let ledger = ProcessMemoryLedger(
            policy: .init(epoch: 1, capBytes: 8 * gib, reserveBytes: 0),
            readUsage: {
                .init(activeBytes: 3 * gib, cacheBytes: cache.reclaimable, systemAvailableBytes: .max)
            })
        let signals = SweepSpy(reclaimable: 0)
        let holder = EngineProcessMemoryOwner(ledger: ledger)
        let owner = EngineProcessMemoryOwner(ledger: ledger, onRefusal: { signals.reclaimable = $0 })
        try holder.replaceCharge(2 * gib)
        // The cache grows by 1 GiB: the 2 GiB promise now exceeds headroom by 1 GiB.
        cache.reclaimable = 4 * gib
        #expect(ledger.snapshot().commitmentDebtBytes == gib)
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) {
            try owner.replaceCharge(gib)
        }
        // A +1 GiB growth fits only once that 1 GiB of debt is gone too.
        #expect(signals.reclaimable == 2 * gib)
    }

    @Test("direct-charge refusals signal a reclaim unless both busy-engine rollbacks are set")
    func engineRefusalSignalFollowsKillSwitches() {
        let sweepOff = ["DARKBLOOM_TTFT_IDLE_CACHE_SWEEP": "0"]
        let retentionOff = ["DARKBLOOM_TTFT_SEGMENT_RETENTION": "0"]
        #expect(GlobalKVCacheBudget.idleCacheSweepEnabled(environment: [:]))
        #expect(!GlobalKVCacheBudget.idleCacheSweepEnabled(environment: sweepOff))
        #expect(EngineV2Factory.segmentRetentionEnabled(environment: [:]))
        #expect(!EngineV2Factory.segmentRetentionEnabled(environment: retentionOff))

        #expect(GlobalKVCacheBudget(environment: [:]).signalsEngineRefusals)
        #expect(GlobalKVCacheBudget(environment: retentionOff).signalsEngineRefusals)
        // Retained segments are still allocator-active memory only a release returns.
        let retentionOnly = GlobalKVCacheBudget(environment: sweepOff)
        #expect(retentionOnly.signalsEngineRefusals && retentionOnly.directChargeRefusalSignal() != nil)
        let rolledBack = GlobalKVCacheBudget(environment: sweepOff.merging(retentionOff) { $1 })
        #expect(!rolledBack.signalsEngineRefusals && rolledBack.directChargeRefusalSignal() == nil)
        let injected = GlobalKVCacheBudget(memorySnapshot: {
            .init(total: 64 * gib, active: 0, cache: 0, systemAvailable: 64 * gib)
        })
        #expect(!injected.signalsEngineRefusals)
    }

    @Test("the segmented factory retains min(2 GiB, grant / 8) with host zeros unless rolled back")
    func segmentedFactoryAppliesRetentionRollbacks() throws {
        let kind = CBv2LayerKind(attention: .full, headDim: 128, kvHeads: 2, queryHeads: 4)
        func config(grant: Int, _ environment: [String: String] = [:]) throws -> PagedKVPoolConfig {
            try EngineV2Factory.makeSegmentedPagedBackend(
                admittedGrantBytes: grant, layerKinds: [kind], layerDTypes: [.bfloat16],
                schedulerConfig: .init(), maxContextLength: 8192, maxBufferLength: 128 << 20,
                environment: environment
            ).pool.config
        }
        let defaults = try config(grant: 8 << 30)
        #expect(defaults.retainedFreeSegmentBytes == 1 << 30 && defaults.hostZeroedSegments)
        #expect(defaults.retainedFreeSegmentIdleSeconds == 30)
        #expect(try config(grant: 64 << 30).retainedFreeSegmentBytes == 2 << 30)
        let deviceFill = try config(grant: 8 << 30, ["DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS": "0"])
        #expect(deviceFill.retainedFreeSegmentBytes == 1 << 30 && !deviceFill.hostZeroedSegments)
        let off = try config(grant: 8 << 30, ["DARKBLOOM_TTFT_SEGMENT_RETENTION": "0"])
        #expect(off.retainedFreeSegmentBytes == 0 && !off.hostZeroedSegments)
    }

    @Test("a load-time release waits for engine steps to drop retained KV segments")
    func loadReleaseWaitsForEngineSteps() async throws {
        let engine = try RetainingEngineStub()
        #expect(engine.parkedBytes > 0)
        #expect(CBv2RetainedKVSegments.retainedBytes >= engine.parkedBytes)
        let steps = engine.start()
        defer { steps.cancel() }
        await GlobalKVCacheBudget.releaseRetainedKVSegments(timeout: .seconds(2))
        #expect(engine.parkedBytes == 0)
    }

    @Test(arguments: ["cached", "mixed", "readopt"])
    func loadReleaseWaitsForIndexedPools(scenario: String) async throws {
        let cached = try RetainingEngineStub(indexed: true)
        let wired = cached.wiredBytes
        try #require(wired > 0 && cached.parkedBytes == 0)
        let parked = scenario == "mixed" ? try RetainingEngineStub() : nil
        let ledger = ProcessMemoryLedger(
            policy: .init(epoch: 1, capBytes: wired, reserveBytes: 0),
            readUsage: { .init(activeBytes: cached.wiredBytes, cacheBytes: 0, systemAvailableBytes: .max) })
        let peer = EngineProcessMemoryOwner(ledger: ledger)
        #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) { try peer.replaceCharge(wired) }
        let epoch = CBv2RetainedKVSegments.releaseEpoch
        let completed = SweepSpy(reclaimable: 0)
        let wait = Task {
            await GlobalKVCacheBudget.releaseRetainedKVSegments(timeout: .seconds(3))
            completed.record("returned")
        }
        defer { wait.cancel() }
        for _ in 0..<500 where CBv2RetainedKVSegments.releaseEpoch == epoch && completed.flushes.isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(CBv2RetainedKVSegments.releaseEpoch == epoch &+ 1)
        if let parked {
            parked.step()
            #expect(parked.parkedBytes == 0)
            try await Task.sleep(for: .milliseconds(20))
            #expect(completed.flushes.isEmpty)
        }
        let live = scenario == "readopt" ? try cached.adopt() : nil
        defer { if let live { cached.release(live) } }
        // Readoption reserves the decode tail too. Measure live backing after
        // that growth, before the sweep gets a chance to release anything.
        let beforeSweep = cached.wiredBytes
        cached.step()
        await wait.value
        #expect(!CBv2RetainedKVSegments.hasReleaseCandidates)
        if live != nil {
            #expect(beforeSweep >= wired)
            #expect(cached.wiredBytes == beforeSweep && cached.reservedBytes > 0)
            #expect(throws: ProcessMemoryLedger.Refusal.insufficientCapacity) { try peer.replaceCharge(wired) }
        } else {
            #expect(cached.wiredBytes == 0)
            try peer.replaceCharge(wired)
            #expect(ledger.snapshot().chargedBytes == wired)
        }
    }

    @Test("a cancelled load stops waiting for engines to drop retained KV segments")
    func cancelledLoadReleaseStopsWaiting() async throws {
        // No engine steps, so the parked backing outlives any wait.
        let engine = try RetainingEngineStub()
        #expect(engine.parkedBytes > 0)
        let started = ContinuousClock.now
        let wait = Task { await GlobalKVCacheBudget.releaseRetainedKVSegments(timeout: .seconds(10)) }
        wait.cancel()
        await wait.value
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(engine.parkedBytes > 0)
    }
}

/// One paged pool holding parked free segments, plus an engine-queue stand-in
/// that honors process-wide release requests at each step like `EngineLoopV2`.
/// Host-zeroed 16 KiB pages keep segment growth free of GPU work.
final class RetainingEngineStub: @unchecked Sendable {
    private let lock = NSLock()
    private let backend: PagedKVBackend

    init(indexed: Bool = false) throws {
        let kind = CBv2LayerKind(attention: .full, headDim: 128, kvHeads: 2, queryHeads: 4)
        backend = try PagedKVBackend(layerKinds: [kind], config: .init(
            capacityBytes: 8 << 20, dtype: .bfloat16, maxPrefillChunk: 512,
            nominalMaxSequenceLength: 2048, maxBufferLength: 16 << 20,
            segmentSizeBytes: 9 * 16_384, retainedFreeSegmentBytes: 4 << 20,
            hostZeroedSegments: true), residentPrefixCache: indexed ? .init(
                blockSize: 32, promptContractID: "sweep", scopeID: "test") : nil)
        backend.pool.preserveIdlePrefixes = indexed
        let rows = try backend.makeSequenceState(layerKinds: [kind], promptLength: 0, maxLength: 64)
        if indexed {
            let row = try #require(rows.first as? PagedSequenceKV)
            for _ in 0..<64 { _ = row.prepareDecodeWrite() }
            let probe = try #require(backend.preparePrefixProbe(tokens: Array(0..<65), cacheSalt: nil))
            try #require(backend.publishResidentPrefixBlocks(state: rows,
                chainHashes: probe.chainHashes, blockIndices: 0..<2) == 2)
        }
        backend.release(rows)
    }

    var wiredBytes: UInt64 { lock.withLock { UInt64(backend.bytesWired) } }
    var reservedBytes: Int { lock.withLock { backend.bytesReserved } }

    func adopt() throws -> [CBv2SequenceKV?] {
        let probe = try #require(backend.preparePrefixProbe(tokens: Array(0..<65), cacheSalt: nil))
        let match = try #require(backend.longestResidentPrefix(for: probe))
        let capability = CBv2PrefixReuseCapability.derive(layerKinds: backend.layerKinds, backend: .pagedFP16)
        // This segmented pool reserves the whole sequence, including the decode tail.
        let plan = try #require(capability.plan(
            matchedBoundary: match.matchedTokens, maximumSequenceLength: 80, reserveFullSequenceTokens: true))
        return try backend.makeSequenceState(sharing: match, plan: plan, layerKinds: backend.layerKinds, maxLength: 80)
    }

    func release(_ rows: [CBv2SequenceKV?]) { backend.release(rows) }

    var parkedBytes: Int { lock.withLock { backend.pool.retainedSegmentBytes } }

    func step() { lock.withLock { backend.pool.releaseRetainedSegmentsIfRequested() } }

    func start() -> Task<Void, Never> {
        Task.detached { [self] in
            while !Task.isCancelled {
                step()
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }
}

/// Parked retained-segment bytes seen when an evicted model shut down.
final class ParkedBytesRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: Int?

    var bytes: Int? { lock.withLock { recorded } }

    func record(_ bytes: Int) { lock.withLock { recorded = bytes } }
}

private final class SweepSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var _reclaimable: UInt64
    private var _flushes: [String] = []

    init(reclaimable: UInt64) { _reclaimable = reclaimable }

    var reclaimable: UInt64 {
        get { lock.withLock { _reclaimable } }
        set { lock.withLock { _reclaimable = newValue } }
    }

    var flushes: [String] { lock.withLock { _flushes } }

    func record(_ flush: String) { lock.withLock { _flushes.append(flush) } }
}

private final class SweepTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}
