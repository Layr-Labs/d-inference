import Foundation
import MLXLMCommon

/// Each registered runtime shares one tracker. A begin marks overlap on both
/// intervals; capture never clears it. This catches other-model work that ended
/// before the next heartbeat, without putting an actor hop on the engine queue.
final class EngineMeasurementActivity: @unchecked Sendable {
    struct Overlap: Sendable {
        var contended = false
        var otherModel = false
        var peakRequests = 1
    }
    private struct Entry {
        let model: String
        var overlap = Overlap()
    }
    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]

    func begin(model: String) -> UUID {
        lock.withLock {
            let id = UUID()
            var entry = Entry(model: model)
            let concurrentRequests = entries.count + 1
            entry.overlap.peakRequests = concurrentRequests
            for (key, old) in entries {
                entry.overlap.contended = true
                entry.overlap.otherModel = entry.overlap.otherModel || old.model != model
                entries[key]?.overlap.peakRequests = max(old.overlap.peakRequests, concurrentRequests)
                entries[key]?.overlap.contended = true
                entries[key]?.overlap.otherModel = old.overlap.otherModel || old.model != model
            }
            entries[id] = entry
            return id
        }
    }

    func snapshot(_ id: UUID) -> Overlap {
        lock.withLock { entries[id]?.overlap ?? Overlap(contended: true, otherModel: true) }
    }

    func end(_ id: UUID) { _ = lock.withLock { entries.removeValue(forKey: id) } }
}

/// One receipt per submission, never keyed solely by a reusable request ID.
final class EnginePrefillReceipt: @unchecked Sendable {
    struct Sample: Sendable {
        let usage: CBv2Usage
        let at: ContinuousClock.Instant
        let overlap: EngineMeasurementActivity.Overlap
        let deadlineRateEvidence: DeadlineRateEvidence?
        let nativeMediaRateEpoch: UUID?
    }
    let activity: EngineMeasurementActivity
    let activityID: UUID
    let deadlineRateEvidence: DeadlineRateEvidence?
    let measurementPurpose: EngineMeasurementPurpose
    /// Survives cell cleanup: a delayed callback must never become serving work.
    let calibrationCell: ModelCalibrationPolicy.Cell?
    private let isolationGuard: CBv2FirstContentEvidenceGuard?
    /// Set only by a native owner-bound submission. This distinguishes its
    /// target-decoder work from text and legacy vision without trusting input
    /// JSON or inferring a model capability from its name.
    let nativeCausalMedia: Bool
    let nativeRateEvidence: NativeMediaRateEvidence?
    private let lock = NSLock()
    private var sample: Sample?
    /// The prompt's overlap and date, fixed at its first committed token by an
    /// engine that reports the prompt only when the request ends.
    private var frozen: (overlap: EngineMeasurementActivity.Overlap, at: ContinuousClock.Instant)?
    private var consumed = false
    private var ended = false
    private var retirementOwned = false

    init(activity: EngineMeasurementActivity, model: String,
        deadlineRateEvidence: DeadlineRateEvidence? = nil,
        isolationGuard: CBv2FirstContentEvidenceGuard? = nil,
        measurementPurpose: EngineMeasurementPurpose = .serving,
        calibrationCell: ModelCalibrationPolicy.Cell? = nil,
        nativeCausalMedia: Bool = false, nativeRateEvidence: NativeMediaRateEvidence? = nil) {
        self.measurementPurpose = measurementPurpose
        self.calibrationCell = calibrationCell
        self.activity = activity
        self.deadlineRateEvidence = deadlineRateEvidence
        self.isolationGuard = isolationGuard
        self.nativeCausalMedia = nativeCausalMedia
        self.nativeRateEvidence = nativeRateEvidence
        activityID = activity.begin(model: model)
    }

    /// For an engine that learns a prompt's reuse only when the request ends
    /// (a cluster's: its ranks report what they restored at the finish): fixes
    /// the prompt's overlap and date at its first committed token, so the
    /// later `complete` files the prompt as it ran, not as the whole request
    /// did. The first call counts; a completed receipt ignores it.
    func freezeAtFirstToken() {
        let overlap = self.overlap
        lock.withLock {
            guard sample == nil, frozen == nil else { return }
            frozen = (overlap, .now)
        }
    }

    func complete(_ usage: CBv2Usage) {
        var overlap = activity.snapshot(activityID)
        if isolationGuard?.isValid == false { overlap.contended = true }
        lock.withLock {
            guard sample == nil else { return }
            sample = Sample(usage: usage, at: frozen?.at ?? .now, overlap: frozen?.overlap ?? overlap,
                deadlineRateEvidence: deadlineRateEvidence?.currentEpoch() == nil ? nil : deadlineRateEvidence,
                nativeMediaRateEpoch: nativeRateEvidence?.completedEpoch())
        }
    }

    func take() -> Sample? {
        lock.withLock {
            guard !consumed, let sample else { return nil }
            consumed = true
            return sample
        }
    }

    /// Token-producing rows of the step that confirmed the first token. The
    /// engine publishes prompt completion from that step right after recording
    /// the row's first step participation, so the snapshot's row sum is that
    /// step's rows; nil before then or when no rows were reported.
    var firstTokenStepRows: UInt64? {
        lock.withLock { sample.map(\.usage.timing.batchRowsSum).flatMap { $0 > 0 ? $0 : nil } }
    }

    var overlap: EngineMeasurementActivity.Overlap {
        var result = activity.snapshot(activityID)
        if isolationGuard?.isValid == false { result.contended = true }
        return result
    }

    /// A consumer terminal can precede engine cleanup. The retirement owner
    /// keeps this interval visible after active-state accounting ends.
    func retainUntilRetirement() {
        lock.withLock { retirementOwned = true }
    }

    func end() {
        end(retirementComplete: false)
    }

    func endAfterRetirement() {
        end(retirementComplete: true)
    }

    private func end(retirementComplete: Bool) {
        let release = lock.withLock {
            guard !ended, !retirementOwned || retirementComplete else { return false }
            ended = true
            return true
        }
        if release { activity.end(activityID) }
    }
    deinit { endAfterRetirement() }
}

/// Actor-owned bounded EWMAs. Equal new rates still increment count and refresh
/// age, while unchanged heartbeat snapshots never rejuvenate an observation.
struct EnginePerformanceMeasurements {
    private struct QualifiedRate {
        let postureEpoch: UUID
        var rate: Rate
    }
    private struct Rate {
        var value: Double
        var count: Int64 = 1
        /// Samples since `value` last restarted (`DeadlineRateFloor`, its same-size lift).
        /// `count` is lifetime and does not restart; the wire carries `count`.
        var run: Int64 = 1
        var at: ContinuousClock.Instant
        mutating func observe(_ tps: Double, at now: ContinuousClock.Instant, restart: Bool,
            keepsNewest: Bool) {
            // A new observation starts a new estimate after an evidence gap;
            // one slow old sample must not poison the next serving window.
            let restarting = restart || now - at > EnginePerformanceMeasurements.freshness
            value = restarting ? tps : 0.3 * tps + 0.7 * value
            run = restarting ? 1 : run == .max ? .max : run + 1
            count = count == .max ? .max : count + 1
            // Completed work can arrive out of order. Freshness follows the
            // newest observation, not the last receipt consumed.
            at = keepsNewest ? max(at, now) : now
        }
        func wire(now: ContinuousClock.Instant) -> PerformanceRateObservation {
            let seconds = max(0, WedgeMonitor.seconds(now - at))
            return .init(tokensPerSecond: value, sampleCount: count,
                sampleAgeMs: Int64(min(Double(Int64.max), seconds * 1_000)))
        }
    }
    private struct Key: Hashable {
        let phase: String
        let prompt: Int
        let context: Int
        let cache: String
        let contended: Bool
        let otherModel: Bool
        let concurrency: Int
    }
    let epoch = UUID().uuidString
    /// `DeadlineAdmissionFixes`: off restores last-receipt freshness.
    var keepsNewestObservationTime = DeadlineAdmissionFixes.enabled
    private var rates: [String: Rate] = [:]
    private var qualifiedRates: [String: QualifiedRate] = [:]
    private var buckets: [Key: Rate] = [:]
    static let maxBuckets = 32
    static let freshness: Duration = .seconds(120)

    func freshRate(_ name: String, now: ContinuousClock.Instant = .now,
        maximumAge: Duration = Self.freshness) -> Double? {
        guard let rate = rates[name], now >= rate.at, now - rate.at <= maximumAge,
            rate.value.isFinite, rate.value > 0 else { return nil }
        return rate.value
    }

    /// Whether usable evidence spans an observation made at `at`. Unlike
    /// `freshRate`, evidence newer than a late observation still covers it,
    /// so delayed completed work never manufactures an evidence gap.
    func coversObservation(_ name: String, at: ContinuousClock.Instant,
        maximumAge: Duration = Self.freshness) -> Bool {
        guard let rate = rates[name], rate.value.isFinite, rate.value > 0 else { return false }
        return at - rate.at <= maximumAge
    }

    /// Age of the newest observation; nil before any.
    func observationAge(_ name: String, now: ContinuousClock.Instant = .now) -> Duration? {
        rates[name].map { max(.zero, now - $0.at) }
    }

    func rateExpiration(_ name: String, maximumAge: Duration = Self.freshness) -> ContinuousClock.Instant? {
        rates[name]?.at.advanced(by: maximumAge)
    }

    /// Only a fresh, uncached, isolated cell in this prompt-size domain can
    /// tighten the aggregate projection. Short cells never certify long work.
    func freshIsolatedPrefillRate(promptTokens: Int, now: ContinuousClock.Instant = .now) -> Double? {
        let bucket = Self.bucket(promptTokens)
        return buckets.compactMap { key, rate -> Double? in
            guard key.phase == "prefill", key.prompt == bucket, key.cache == "cold",
                !key.contended, !key.otherModel, now >= rate.at, now - rate.at <= Self.freshness,
                rate.value.isFinite, rate.value > 0 else { return nil }
            return rate.value
        }.min()
    }

    /// The same-size lift of `DeadlineRateFloor`: the slowest fresh, uncached, CONTENDED
    /// cell in this prompt-size band, across context, concurrency and
    /// other-model cells, that holds at least `minimumRun` samples since its
    /// value last restarted. Nil without one.
    func freshContendedPrefillRate(promptTokens: Int, minimumRun: Int64,
        now: ContinuousClock.Instant = .now) -> Double? {
        let bucket = Self.bucket(promptTokens)
        return buckets.compactMap { key, rate -> Double? in
            guard key.phase == "prefill", key.prompt == bucket, key.cache == "cold", key.contended,
                rate.run >= minimumRun, now >= rate.at, now - rate.at <= Self.freshness,
                rate.value.isFinite, rate.value > 0 else { return nil }
            return rate.value
        }.min()
    }

    func freshDeadlineRate(_ name: String, postureEpoch: UUID,
        now: ContinuousClock.Instant = .now, maximumAge: Duration = Self.freshness) -> Double? {
        guard let qualified = qualifiedRates[name], qualified.postureEpoch == postureEpoch,
            now >= qualified.rate.at, now - qualified.rate.at <= maximumAge else { return nil }
        return qualified.rate.value
    }

    func deadlineRateExpiration(_ name: String, postureEpoch: UUID,
        maximumAge: Duration = Self.freshness) -> ContinuousClock.Instant? {
        guard let qualified = qualifiedRates[name], qualified.postureEpoch == postureEpoch else { return nil }
        return qualified.rate.at.advanced(by: maximumAge)
    }

    mutating func observe(
        _ name: String, tps: Double, prompt: Int, context: Int,
        cache: String, overlap: EngineMeasurementActivity.Overlap,
        at now: ContinuousClock.Instant = .now, deadlinePostureEpoch: UUID? = nil,
        recordAggregate: Bool = true, restartEstimate: Bool = false
    ) {
        guard tps.isFinite, tps > 0 else { return }
        let newest = keepsNewestObservationTime
        if recordAggregate {
            if var rate = rates[name] { rate.observe(tps, at: now, restart: restartEstimate, keepsNewest: newest); rates[name] = rate }
            else { rates[name] = Rate(value: tps, at: now) }
        }
        if recordAggregate, let deadlinePostureEpoch,
            ["isolated_prefill", "contended_prefill", "decode"].contains(name) {
            var rate: Rate
            if let previous = qualifiedRates[name], previous.postureEpoch == deadlinePostureEpoch {
                rate = previous.rate
                rate.observe(tps, at: now, restart: restartEstimate, keepsNewest: newest)
            } else {
                rate = Rate(value: tps, at: now)
            }
            // Keep producer counts monotonic even if no heartbeat observed the
            // transition. A new epoch starts its EWMA with only its own work.
            rate.count = rates[name]!.count
            qualifiedRates[name] = QualifiedRate(postureEpoch: deadlinePostureEpoch, rate: rate)
        }
        guard name == "isolated_prefill" || name == "contended_prefill" || name == "reuse_prefill"
            || name == "decode" || name == "native_media_prefill" else { return }
        let phase = name == "native_media_prefill" ? name : name == "decode" ? "decode" : "prefill"
        let key = Key(phase: phase,
            prompt: Self.bucket(prompt), context: Self.bucket(context), cache: cache,
            contended: overlap.contended, otherModel: overlap.otherModel, concurrency: min(64, max(1, overlap.peakRequests)))
        if var rate = buckets[key] { rate.observe(tps, at: now, restart: restartEstimate, keepsNewest: newest); buckets[key] = rate }
        else {
            if buckets.count >= Self.maxBuckets,
                let oldest = buckets.min(by: { $0.value.at < $1.value.at })?.key {
                buckets.removeValue(forKey: oldest)
            }
            buckets[key] = Rate(value: tps, at: now)
        }
    }

    static func bucket(_ tokens: Int) -> Int {
        for ceiling in [1_024, 4_096, 16_384, 32_768, 65_536] where tokens <= ceiling { return ceiling }
        return 131_072
    }

    func snapshot(now: ContinuousClock.Instant = .now) -> PerformanceMeasurements {
        let workload = buckets.map { key, rate in
            PerformanceWorkloadBucket(phase: key.phase, promptTokenBucket: key.prompt,
                contextTokenBucket: key.context, cacheState: key.cache,
                contention: key.contended ? "contended" : "isolated",
                otherModelActivity: key.otherModel, observation: rate.wire(now: now), concurrentRequests: key.concurrency)
        }.sorted {
            if $0.concurrentRequests != $1.concurrentRequests {
                return ($0.concurrentRequests ?? 0) < ($1.concurrentRequests ?? 0)
            }
            return ($0.phase, $0.promptTokenBucket, $0.contextTokenBucket, $0.cacheState, $0.contention, $0.otherModelActivity ? 1 : 0)
                < ($1.phase, $1.promptTokenBucket, $1.contextTokenBucket, $1.cacheState, $1.contention, $1.otherModelActivity ? 1 : 0)
        }
        return PerformanceMeasurements(epoch: epoch,
            isolatedPrefill: rates["isolated_prefill"]?.wire(now: now),
            contendedPrefill: rates["contended_prefill"]?.wire(now: now),
            decode: rates["decode"]?.wire(now: now),
            deliveredDecode: rates["delivered_decode"]?.wire(now: now),
            endToEnd: rates["end_to_end"]?.wire(now: now), workloadBuckets: workload)
    }

    /// Preserve the engine/counter epoch and explicit metadata object. Missing
    /// current-posture phase fields clear coordinator freshness; omitting the
    /// entire object would incorrectly activate its legacy-EWMA fallback.
    func deadlineSnapshot(now: ContinuousClock.Instant = .now, postureEpoch: UUID?) -> PerformanceMeasurements {
        var result = snapshot(now: now)
        func matching(_ name: String) -> PerformanceRateObservation? {
            guard let postureEpoch, let qualified = qualifiedRates[name],
                qualified.postureEpoch == postureEpoch else { return nil }
            return qualified.rate.wire(now: now)
        }
        result.isolatedPrefill = matching("isolated_prefill")
        result.contendedPrefill = matching("contended_prefill")
        result.decode = matching("decode")
        return result
    }
}
