import Foundation
import MLX
import MLXLMCommon

/// Process-wide KV-cache reservation budget shared by all loaded model
/// schedulers. MLX active/cache counters are global, so per-scheduler token
/// budgets can otherwise admit requests against the same apparent headroom.
public actor GlobalKVCacheBudget {
    nonisolated let serviceBudget: WholeMacServiceBudget

    /// The four memory figures an admission decision needs: physical total, MLX's
    /// own active + cache, and the OS's real free RAM (the cross-process view).
    public struct MemorySnapshot: Sendable {
        public var total: UInt64
        public var active: UInt64
        public var cache: UInt64
        public var systemAvailable: UInt64
    }

    nonisolated let visionFeatureCacheBudget: VisionFeatureCacheBudget
    nonisolated let processLedger: ProcessMemoryLedger
    /// The RAM-only prefix tier's entries, charged here and yielding to this
    /// budget's refused charges. `.shared` outside tests.
    nonisolated let memoryOnlyPool: MemoryOnlyCheckpointPool
    nonisolated let physicalMemoryBytes: UInt64
    /// What macOS has available at this moment (`SystemMemory.currentFreeAndPageCacheBytes`).
    nonisolated let currentSystemAvailable: @Sendable () -> UInt64?
    nonisolated let loadReserveBytes: UInt64
    /// The operator's `memory_reserve_gb` this budget honors, in bytes.
    nonisolated let configReserveBytes: UInt64
    private var policyEpoch: UInt64 = 1
    /// Owner push epochs reject stale serving-set reserve changes.
    private var lastActivationReserveEpoch: UInt64 = 0
    private let clockNow: @Sendable () -> ContinuousClock.Instant

    /// Reservation age is diagnostic only. The owning request or load releases
    /// its charge after its actual resources retire; elapsed time is no proof.
    struct Reservation: Sendable {
        var state: ProcessMemoryLedger.OwnerState
        var bytes: UInt64 { state.chargedBytes }
        let createdAt: ContinuousClock.Instant
    }

    private var reservations: [String: Reservation] = [:]
    var pendingLoads: [ProcessMemoryLedger.Owner: PendingLoadRecord] = [:]
    var pendingLoadIDs: [String: ProcessMemoryLedger.Owner] = [:]

    // MARK: - Sustained-rejection diagnostics

    private var rejectionStreakStart: ContinuousClock.Instant?
    private var lastRejectionAt: ContinuousClock.Instant?
    private var lastAuditAt: ContinuousClock.Instant?
    private let sustainedRejectionAuditThreshold: Duration
    private let rejectionStreakContinuityWindow: Duration
    private let auditMinInterval: Duration
    private let emitAuditEvent: @Sendable (TelemetrySeverity, String, [String: AnyCodableValue]) -> Void

    /// Audit continuous rejection after two minutes; sparse requests restart
    /// the streak and progress clears it. Audits never release reservations.
    static let defaultSustainedRejectionAuditThreshold: Duration = .seconds(120)
    static let defaultRejectionStreakContinuityWindow: Duration = .seconds(30)
    static let defaultAuditMinInterval: Duration = .seconds(60)

    /// The reclaimable-pool flush runs in this reclaimer, off the budget actor.
    /// The admission paths only ever signal it (non-blocking); the blocking GPU
    /// sync happens on the reclaimer's executor, so the budget actor is never
    /// blocked on a GPU synchronize — the invariant this design exists to
    /// guarantee.
    private let reclaimer: KVPoolReclaimer
    static let defaultSelfHealMinInterval: Duration = KVPoolReclaimer.defaultMinInterval
    /// The reclaimer's fenced flush of MLX's buffer cache.
    private nonisolated let flushCache: @Sendable () -> Void
    /// Refused charges by owners that bypass request reservations (paged
    /// engine growth, native MiMo media work) signal the same shortfall-gated
    /// reclaim as request reservations, because busy engines keep memory no
    /// proactive sweep returns while headroom is healthy
    /// (`busyEnginesKeepReclaimableMemory`).
    nonisolated let signalsEngineRefusals: Bool

    /// `DARKBLOOM_TTFT_IDLE_CACHE_SWEEP=0` restores the threshold-only sweep,
    /// which may flush between busy engines' steps.
    static let idleCacheSweepEnvironmentKey = "DARKBLOOM_TTFT_IDLE_CACHE_SWEEP"

    static func idleCacheSweepEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[idleCacheSweepEnvironmentKey] != "0"
    }

    /// Busy engines keep memory that only an explicit release returns: MLX's
    /// buffer pool (the idle-gated sweep) or retained free KV segments. Load
    /// gates then release both once before evicting, and refused direct
    /// charges request a reclaim (`directChargeRefusalSignal`). False only
    /// when both rollbacks are set.
    static func busyEnginesKeepReclaimableMemory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        idleCacheSweepEnabled(environment: environment)
            || EngineV2Factory.segmentRetentionEnabled(environment: environment)
    }

    /// Ask engines to drop retained free KV segments, then wait briefly for it
    /// (idle engines honor it within a recheck, busy ones at their next step)
    /// so a load-time resample sees that memory. Host-zeroed backing returns
    /// to the OS when dropped; device-filled backing reaches the MLX cache.
    /// A cancelled caller stops waiting; the request itself still stands.
    /// A cached-only candidate can become live again. Its acknowledgement
    /// is not a byte refund: admission must resample actual memory.
    static func releaseRetainedKVSegments(timeout: Duration = .milliseconds(250)) async {
        guard CBv2RetainedKVSegments.hasReleaseCandidates else { return }
        CBv2RetainedKVSegments.requestRelease()
        let deadline = ContinuousClock.now + timeout
        while CBv2RetainedKVSegments.hasReleaseCandidates, ContinuousClock.now < deadline {
            do { try await taskSleep(.milliseconds(2)) } catch { return }
        }
    }

    /// Swift initializes this once, on first use. Keep constructors free of MLX
    /// access so callers can bind the immutable runtime metallib before serving.
    /// The ledger invokes this before its lock; native owners warm it even earlier,
    /// before their Admission exists. Later calls do no allocator initialization.
    private static let allocatorReady: Void = { _ = Memory.snapshot() }()

    public init(
        capFraction: Double? = nil,
        activationReserveBytes: UInt64? = nil,
        configReserveBytes: UInt64 = 0,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let serviceBudget = WholeMacServiceBudget()
        self.serviceBudget = serviceBudget
        self.sustainedRejectionAuditThreshold = Self.defaultSustainedRejectionAuditThreshold
        self.rejectionStreakContinuityWindow = Self.defaultRejectionStreakContinuityWindow
        self.clockNow = { .now }
        self.auditMinInterval = Self.defaultAuditMinInterval
        self.emitAuditEvent = { severity, message, fields in
            TelemetryClient.shared.emit(
                kind: .engineHealth, severity: severity, message: message, fields: fields)
        }
        // Fence async GPU completion before freeing buffers, matching the engine's
        // own reclaim paths (avoids the IOKit completeMemory race seen on M4).
        let clearCache: @Sendable () -> Void = {
            let deviceActivity = serviceBudget.beginUnboundedActivity()
            defer { deviceActivity.finish() }
            MLX.Stream().synchronize()
            MLX.Memory.clearCache()
        }
        let snapshot: @Sendable () -> MemorySnapshot = {
            let mlx = Memory.snapshot()
            return MemorySnapshot(
                total: ProcessInfo.processInfo.physicalMemory,
                active: UInt64(max(0, mlx.activeMemory)),
                cache: UInt64(max(0, mlx.cacheMemory)),
                // Real OS-free RAM; `.max` falls back to the MLX-only view.
                systemAvailable: SystemMemory.availableBytes() ?? .max)
        }
        let total = ProcessInfo.processInfo.physicalMemory
        self.physicalMemoryBytes = total
        self.currentSystemAvailable = { SystemMemory.currentFreeAndPageCacheBytes() }
        self.configReserveBytes = configReserveBytes
        self.loadReserveBytes = UnifiedMemoryCap.loadReserveBytes(
            physicalBytes: total, configReserveBytes: configReserveBytes, capFraction: capFraction)
        let ledger = Self.makeLedger(
            total: total, capFraction: capFraction, activationReserveBytes: activationReserveBytes,
            configReserveBytes: configReserveBytes,
            prepareUsage: { _ = Self.allocatorReady }, snapshot: snapshot, memoryOnlyPool: .shared,
            environment: environment)
        self.processLedger = ledger
        self.memoryOnlyPool = .shared
        self.visionFeatureCacheBudget = VisionFeatureCacheBudget(ledger: ledger)
        let idleSweep = Self.idleCacheSweepEnabled(environment: environment)
        self.signalsEngineRefusals = Self.busyEnginesKeepReclaimableMemory(environment: environment)
        self.flushCache = clearCache
        self.reclaimer = KVPoolReclaimer(
            clearCache: clearCache,
            reclaimableBytes: { snapshot().cache },
            isReclaimAllowed: {
                let registry = MiMoV26NativeLoadRegistry.shared
                // Failed GLM owners retain their arrays and ledger claims. An
                // allocator cache trim frees only unowned cached allocations;
                // it neither retires those owners nor refunds their claims.
                return !registry.hasRetainedFault && !registry.hasUnretiredClosingTransactions
            },
            sweepWindow: { pool in
                guard idleSweep else { return .pressure }
                return KVPoolReclaimer.proactiveWindow(
                    idle: serviceBudget.isIdle(for: KVPoolReclaimer.idleSweepDelay),
                    reclaimableBytes: pool, remainingBytes: ledger.snapshot().remainingBytes,
                    releasableBytes: UInt64(MemoryOnlyCheckpointPool.shared.heldFiles?.bytesInUse ?? 0),
                    thresholdBytes: KVPoolReclaimer.defaultProactiveThresholdBytes)
            },
            idleClearCache: {
                // No device activity is reported, so an idle Mac keeps its
                // deadline quiescence and any idle calibration session. A
                // request admitted since the window check keeps its warm pool;
                // the clear itself runs inside the idle check, so one arriving
                // meanwhile is admitted after it.
                guard serviceBudget.isIdle(for: KVPoolReclaimer.idleSweepDelay) else { return false }
                MLX.Stream().synchronize()
                return serviceBudget.performIfIdle(for: KVPoolReclaimer.idleSweepDelay) {
                    MLX.Memory.clearCache()
                }
            },
            releaseRetained: { CBv2RetainedKVSegments.requestRelease() })
    }

    init(
        capFraction: Double? = nil,
        activationReserveBytes: UInt64? = nil,
        configReserveBytes: UInt64 = 0,
        memorySnapshot: @escaping @Sendable () -> MemorySnapshot,
        currentSystemAvailable: @escaping @Sendable () -> UInt64? = { nil },
        serviceBudget suppliedServiceBudget: WholeMacServiceBudget? = nil,
        clearCache: @escaping @Sendable () -> Void = {},
        selfHealMinInterval: Duration = GlobalKVCacheBudget.defaultSelfHealMinInterval,
        reclaimer: KVPoolReclaimer? = nil,
        sustainedRejectionAuditThreshold: Duration = GlobalKVCacheBudget.defaultSustainedRejectionAuditThreshold,
        rejectionStreakContinuityWindow: Duration = GlobalKVCacheBudget.defaultRejectionStreakContinuityWindow,
        auditMinInterval: Duration = GlobalKVCacheBudget.defaultAuditMinInterval,
        clockNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        emitAuditEvent: @escaping @Sendable (TelemetrySeverity, String, [String: AnyCodableValue]) -> Void = { _, _, _ in },
        memoryOnlyPool: MemoryOnlyCheckpointPool = .shared,
        environment: [String: String] = [:]
    ) {
        self.memoryOnlyPool = memoryOnlyPool
        let serviceBudget = suppliedServiceBudget ?? WholeMacServiceBudget()
        self.serviceBudget = serviceBudget
        let total = memorySnapshot().total
        self.physicalMemoryBytes = total
        self.currentSystemAvailable = currentSystemAvailable
        self.configReserveBytes = configReserveBytes
        self.loadReserveBytes = UnifiedMemoryCap.loadReserveBytes(
            physicalBytes: total, configReserveBytes: configReserveBytes, capFraction: capFraction)
        let ledger = Self.makeLedger(
            total: total, capFraction: capFraction, activationReserveBytes: activationReserveBytes,
            configReserveBytes: configReserveBytes, snapshot: memorySnapshot, memoryOnlyPool: memoryOnlyPool,
            environment: environment)
        self.processLedger = ledger
        self.visionFeatureCacheBudget = VisionFeatureCacheBudget(ledger: ledger)
        self.sustainedRejectionAuditThreshold = sustainedRejectionAuditThreshold
        self.rejectionStreakContinuityWindow = rejectionStreakContinuityWindow
        self.clockNow = clockNow
        self.auditMinInterval = auditMinInterval
        self.emitAuditEvent = emitAuditEvent
        self.signalsEngineRefusals = false
        let fencedClearCache: @Sendable () -> Void = {
            let deviceActivity = serviceBudget.beginUnboundedActivity()
            defer { deviceActivity.finish() }
            clearCache()
        }
        self.flushCache = fencedClearCache
        self.reclaimer = reclaimer ?? KVPoolReclaimer(
            clearCache: fencedClearCache,
            reclaimableBytes: { memorySnapshot().cache },
            minInterval: selfHealMinInterval,
            // Tests that don't pin a threshold should never trip the proactive
            // sweep on their tiny synthetic pools — keep the production default.
            proactiveThresholdBytes: KVPoolReclaimer.defaultProactiveThresholdBytes)
    }

    /// Replace the activation reserve this budget carves out of the cap.
    /// Called by the owner when its advertised serving set changes (a
    /// prefetch-verified build was advertised, or a superseded build dropped)
    /// with the freshly resolved
    /// `UnifiedMemoryCap.resolvedActivationReserveBytes(modelIDs:)` — the
    /// raise must land BEFORE the added model becomes loadable so a decode
    /// step of the new model can never run against the smaller reserve.
    /// Passing nil restores the flat default resolution.
    ///
    /// `epoch`: the owner's monotonic push sequence, stamped under the
    /// owner's actor isolation. Cross-actor jobs from different tasks are
    /// not FIFO, so two concurrent set mutations can deliver their pushes
    /// out of order — a stale value landing last would leave the budget
    /// admitting against a reserve the serving set no longer resolves to.
    /// A push whose epoch is not newer than the last applied one is
    /// DISCARDED. nil (tests/simple callers) applies unconditionally and
    /// leaves the recorded epoch untouched.
    public func setActivationReserveBytes(_ bytes: UInt64?, epoch: UInt64? = nil) {
        if let epoch {
            guard epoch > lastActivationReserveEpoch else { return }
            lastActivationReserveEpoch = epoch
        }
        policyEpoch += 1
        let previous = processLedger.policySnapshot()
        processLedger.updatePolicy(.init(
            epoch: policyEpoch, capBytes: previous.capBytes,
            reserveBytes: bytes ?? UnifiedMemoryCap.resolvedActivationReserveBytes()))
    }

    public func reserve(requestID: String, kvBytesPerToken: Int, tokenCount: Int) -> Bool {
        guard kvBytesPerToken > 0, tokenCount > 0 else { return false }
        guard !reservationExists(requestID) else { return false }
        let (bytesNeeded, overflow) = UInt64(kvBytesPerToken).multipliedReportingOverflow(by: UInt64(tokenCount))
        if overflow { return false }
        return commit(requestID: requestID, bytes: bytesNeeded)
    }

    public func release(requestID: String) {
        guard let reservation = reservations.removeValue(forKey: requestID) else { return }
        // Legacy host/request owners have no materialized coverage. The native
        // engine owner is separate and retires exclusively through its lease.
        do {
            _ = try processLedger.replaceCharge(
                owner: reservation.state.owner, expectedRevision: reservation.state.revision,
                expectedPolicyEpoch: 0, chargedBytes: 0)
            _ = processLedger.retire(reservation.state.owner)
        } catch {
            // Preserve correlation if an ownership invariant failed; never erase
            // the only diagnostic record of a still-charged owner.
            reservations[requestID] = reservation
            return
        }
        recordReservationProgress()
    }

    /// Reserve an arbitrary BYTE amount against the same live cap headroom KV
    /// uses. For non-KV unified-memory consumers that the cap would otherwise be
    /// blind to — notably VLM media decode (CIImage rasters + Swift Data pixel
    /// buffers live in the same unified RAM as MLX arrays but are NOT counted by
    /// MLX.GPU.active/cache). Reserving here makes those bytes share the 90% cap:
    /// the decode is admitted only if it fits alongside resident weights + KV +
    /// activations, and rejected (caller surfaces 429/retry) otherwise. Returns
    /// false if it won't fit or the id is already reserved. Pair with `release`.
    public func reserveBytes(requestID: String, bytes: UInt64) -> Bool {
        guard bytes > 0 else { return false }
        guard !reservationExists(requestID) else { return false }
        return commit(requestID: requestID, bytes: bytes)
    }

    /// Atomically resize an existing raw-byte reservation after encrypted file
    /// estimates have been rehydrated into exact MLX arrays.
    public func resizeReservationBytes(requestID: String, bytes: UInt64) -> Bool {
        guard bytes > 0, var current = reservations[requestID] else { return false }
        let state = current.state
        func charge() throws -> ProcessMemoryLedger.OwnerState {
            try processLedger.replaceCharge(
                owner: state.owner, expectedRevision: state.revision,
                expectedPolicyEpoch: processLedger.policySnapshot().epoch, chargedBytes: bytes)
        }
        do {
            do { current.state = try charge() }
            catch where bytes > current.bytes && yieldMemoryOnlyTier(for: bytes - current.bytes) {
                current.state = try charge()
            }
        } catch {
            if bytes > current.bytes { recordReservationRefusal(bytes: bytes - current.bytes) }
            return false
        }
        reservations[requestID] = current
        recordReservationProgress()
        return true
    }

    /// Atomically shrink an existing reservation to a smaller byte count,
    /// freeing the difference. `reserve`/`release` cannot express a shrink:
    /// `reserve` refuses when an entry already exists for the id, and a
    /// release-then-reserve is non-atomic — a concurrent submit could grab the
    /// freed headroom in between, making the re-reserve spuriously fail and
    /// stranding the request with NO reservation. This only ever lowers the
    /// reserved bytes (never grows, never fails), so it is safe to call on the
    /// fallback path where a planned restore did not materialize and the request
    /// must drop back to its cold-prefill footprint. No-op if the id is unknown.
    public func reduceReservation(requestID: String, kvBytesPerToken: Int, tokenCount: Int) {
        guard let current = reservations[requestID], kvBytesPerToken > 0, tokenCount > 0 else { return }
        let (bytes, overflow) = UInt64(kvBytesPerToken).multipliedReportingOverflow(by: UInt64(tokenCount))
        let newBytes = overflow ? UInt64.max : bytes
        if newBytes < current.bytes {
            _ = resizeReservationBytes(requestID: requestID, bytes: newBytes)
        }
    }

    /// Total owned C, including materialized native backing. Admission readers
    /// must use memoryHeadroomSnapshot().unmaterializedCommittedBytes instead.
    public func outstandingReservedBytes() -> UInt64 {
        processLedger.snapshot().chargedBytes
    }

    /// Whether `bytes` would fit once every request reservation held now is
    /// released: the owner's memory wait holds a request this budget refuses
    /// only while it would (`EngineV2Bridge.ownerMemoryRefusal`). Loads and
    /// other charges are not counted as freeable.
    func holdsOnceRequestsRelease(bytes: UInt64) -> Bool {
        let held = reservations.values.reduce(UInt64(0)) { total, reservation in
            let (sum, overflow) = total.addingReportingOverflow(reservation.bytes)
            return overflow ? .max : sum
        }
        let (freeable, overflow) = processLedger.snapshot().remainingBytes.addingReportingOverflow(held)
        return overflow || bytes <= freeable
    }

    private func commit(requestID: String, bytes: UInt64) -> Bool {
        if bytes > processLedger.snapshot().remainingBytes { visionFeatureCacheBudget.trim() }
        let owner = processLedger.createOwner(category: .kvCache)
        func charge() throws -> ProcessMemoryLedger.OwnerState {
            try processLedger.replaceCharge(
                owner: owner.owner, expectedRevision: owner.revision,
                expectedPolicyEpoch: processLedger.policySnapshot().epoch, chargedBytes: bytes)
        }
        do {
            let accepted: ProcessMemoryLedger.OwnerState
            do { accepted = try charge() } catch where yieldMemoryOnlyTier(for: bytes) { accepted = try charge() }
            reservations[requestID] = Reservation(state: accepted, createdAt: clockNow())
        } catch {
            _ = processLedger.retire(owner.owner)
            recordReservationRefusal(bytes: bytes)
            return false
        }
        recordReservationProgress()
        return true
    }

    func recordReservationProgress() {
        rejectionStreakStart = nil
        lastRejectionAt = nil
    }

    func reservationExists(_ requestID: String) -> Bool {
        reservations[requestID] != nil || pendingLoadIDs[requestID] != nil
    }

    /// Read-only charged bytes of each request reservation, by request ID, for
    /// local diagnostics. Pending LOAD claims live in `pendingLoads`.
    func reservationBytesSnapshot() -> [String: UInt64] {
        reservations.mapValues(\.bytes)
    }

    func reservationClockNow() -> ContinuousClock.Instant { clockNow() }

    /// The RAM-only prefix tier holds headroom a request's charge takes first:
    /// when its entries cover the shortfall, the least recently used ones are
    /// released here, synchronously, so the caller's charge can be retried once.
    private func yieldMemoryOnlyTier(for bytes: UInt64) -> Bool {
        let pool = memoryOnlyPool
        let available = processLedger.snapshot().remainingBytes
        guard bytes > available else { return false }
        let shortfall = bytes - available
        guard shortfall <= pool.bytesInUse else { return false }
        return pool.release(bytes: shortfall, reason: .shortfall)
    }

    func recordReservationRefusal(bytes: UInt64) {
        let available = processLedger.snapshot().remainingBytes
        if bytes > available { reclaimer.scheduleReclaim(shortfall: bytes - available) }
        recordCommitRejection()
    }

    // MARK: - Sustained-rejection diagnostics

    /// Rate-limited diagnosis of continuous capacity rejection. A long decode
    /// or load can legitimately retain the entire budget while new arrivals
    /// fail. Log its ownership; only its actual release can refund the charge.
    private func recordCommitRejection() {
        let now = clockNow()
        if let previous = lastRejectionAt, now - previous > rejectionStreakContinuityWindow {
            // Idle gap: two rejections minutes apart are sparse traffic, not
            // a black hole — a genuinely wedged box under coordinator
            // routing rejects many times per continuity window.
            rejectionStreakStart = nil
        }
        lastRejectionAt = now
        if rejectionStreakStart == nil {
            rejectionStreakStart = now
            return
        }
        guard let streakStart = rejectionStreakStart,
            now - streakStart >= sustainedRejectionAuditThreshold
        else { return }
        if let last = lastAuditAt, now - last < auditMinInterval { return }
        lastAuditAt = now

        let headroom = memoryHeadroomSnapshot()
        let requestRows = reservations.map { id, reservation in
            "\(id)=\(reservation.bytes)B age=\(Int((now - reservation.createdAt).components.seconds))s"
        }
        let loadRows = pendingLoads.values.map { reservation in
            "\(reservation.requestID)=\(reservation.state.chargedBytes)B "
                + "age=\(Int((now - reservation.createdAt).components.seconds))s"
        }
        let table = (requestRows + loadRows).sorted().joined(separator: ", ")
        let streakSeconds = Int((now - streakStart).components.seconds)
        emitAuditEvent(
            .error,
            "kv budget: every reservation rejected for \(streakSeconds)s — auditing reservation table",
            [
                "operation": .string("kv_budget_sustained_rejection"),
                "streak_seconds": .int(streakSeconds),
                "reservation_count": .int(headroom.ownerCount),
                "reserved_bytes": .string(String(headroom.totalOwnedBytes)),
                "mlx_active_bytes": .string(String(headroom.activeBytes)),
                "mlx_cache_bytes": .string(String(headroom.cacheBytes)),
                "system_available_bytes": .string(String(headroom.systemAvailableBytes)),
                "reservations": .string(table),
            ])
    }

    /// Returns MLX's cached buffers to the system now, under the reclaimer's
    /// fence. The caller decides that reclamation is safe.
    nonisolated func returnCachedBuffers() { flushCache() }

    /// Trigger a proactive, rate-limited, threshold-gated background sweep of the
    /// reclaimable MLX pool so admission headroom stays healthy under sustained
    /// load without any inline flush. Its `KVPoolReclaimer.SweepWindow` returns
    /// freed KV/activation buffers to the OS once the Mac idles; while engines
    /// serve, the pool stays up to the cache limit unless it crowds out headroom.
    /// Non-blocking and `nonisolated` (it touches no actor state — only the
    /// immutable reclaimer and service budget). Driven periodically by
    /// ProviderLoop's capacity-refresh tick and StandaloneServer's sweep task.
    /// A flush is device work that cancels an idle calibration or shape
    /// warmup; a long warmup cell would then never finish between ticks.
    /// The session's bounded transient buffers wait for the next tick. The
    /// queued sweep checks again when it runs, so a session started after
    /// this signal (the provider tick starts sessions later) is not cancelled.
    public nonisolated func proactiveReclaimSweep() {
        let idleCalibration = serviceBudget.idleCalibration
        guard !idleCalibration.hasSession else { return }
        reclaimer.scheduleSweep(deferredWhile: { idleCalibration.hasSession })
    }

    /// Heartbeat-facing cumulative reclaim counters. The snapshot is lock-backed
    /// and never hops the reclaimer actor, so a GPU synchronize already running
    /// there cannot delay capacity reporting or request admission.
    nonisolated func cacheReclaimerTelemetrySnapshot() -> KVPoolReclaimer.TelemetrySnapshot {
        reclaimer.telemetrySnapshot()
    }

    nonisolated func makeEngineMemoryOwner() -> EngineProcessMemoryOwner {
        EngineProcessMemoryOwner(ledger: processLedger, onRefusal: directChargeRefusalSignal())
    }

    /// The non-blocking shortfall signal for an owner that charges the ledger
    /// directly; nil unless `signalsEngineRefusals`.
    nonisolated func directChargeRefusalSignal() -> (@Sendable (UInt64) -> Void)? {
        guard signalsEngineRefusals else { return nil }
        let reclaimer = reclaimer, pool = memoryOnlyPool
        return { shortfall in
            // Called under the engine's admission lock: the RAM-only prefix tier
            // yields off it, and the engine retries at its next step.
            if pool.bytesInUse > 0 {
                Task.detached { pool.release(bytes: shortfall, reason: .shortfall) }
            }
            reclaimer.scheduleReclaim(shortfall: shortfall)
        }
    }

    private static func makeLedger(
        total: UInt64, capFraction: Double?, activationReserveBytes: UInt64?,
        configReserveBytes: UInt64, prepareUsage: @escaping @Sendable () -> Void = {},
        snapshot: @escaping @Sendable () -> MemorySnapshot, memoryOnlyPool: MemoryOnlyCheckpointPool,
        environment: [String: String]
    ) -> ProcessMemoryLedger {
        let cap = UnifiedMemoryCap.hardCapBytes(physicalBytes: total, capFraction: capFraction)
        let operatorCap = total > configReserveBytes ? total - configReserveBytes : 0
        return ProcessMemoryLedger(
            policy: .init(
                epoch: 1, capBytes: min(cap, operatorCap),
                reserveBytes: activationReserveBytes ?? UnifiedMemoryCap.resolvedActivationReserveBytes()),
            prepareUsage: prepareUsage,
            readUsage: {
                let current = snapshot()
                // Checkpoints waiting in memory are charged to this ledger and
                // missing from what the OS has free: count them once.
                let waiting = UInt64(memoryOnlyPool.heldFiles?.bytesInUse ?? 0)
                let (available, overflow) = current.systemAvailable.addingReportingOverflow(waiting)
                return .init(
                    activeBytes: current.active, cacheBytes: current.cache,
                    systemAvailableBytes: overflow ? .max : available)
            }, environment: environment)
    }

    // MARK: - Test support

    /// The off-actor reclaimer, so tests can drive `reclaimIfNeeded`/`sweep`
    /// deterministically (they run the injected `clearCache` synchronously on the
    /// reclaimer actor) instead of racing the fire-and-forget signal tasks.
    var reclaimerForTesting: KVPoolReclaimer { reclaimer }

    func rejectionStreakArmedForTesting() -> Bool {
        rejectionStreakStart != nil || lastRejectionAt != nil
    }

    /// Current reservation ids, so tests can assert the ledger is empty (or
    /// holds exactly the expected live entries) after a load/audit sequence.
    func reservationIDsForTesting() -> [String] {
        Array(reservations.keys) + Array(pendingLoadIDs.keys)
    }
}
