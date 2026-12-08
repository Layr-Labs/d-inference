import Foundation
import Logging
import MLXLMCommon

extension EngineV2Bridge {
    private static let evidenceProbeLogger = Logger(label: "darkbloom.DeadlineRefusals")

    /// Called after slot publication and on capacity ticks, never on scan or
    /// attestation. Ordinary autoregressive and native block engines bootstrap once per loaded
    /// configuration; native MiMo retains its periodic maintenance plan. After
    /// its bootstrap an ordinary engine probes again only when refusals that
    /// stale evidence explains ask for it (`DeadlineRefusalStreak`).
    @discardableResult
    func startModelCalibrationIfNeeded(requireNominalPosture: Bool = true,
        now: ContinuousClock.Instant = .now,
        onRetired: (@Sendable () async -> Void)? = nil) -> Bool {
        let continuous = nativeTransactionID != nil
        // Early serving or partial samples must not suppress an unfinished bootstrap.
        let unfinishedBootstrap = !modelCalibration.bootstrapCompleted
        let evidenceRefresh = !continuous && !unfinishedBootstrap
            && evidenceProbePermitted(requireNominalPosture: requireNominalPosture, at: now)
        // Bounded probes never qualify a reviewed deadline timing envelope.
        guard ownedEngine is EngineV2 || ownedEngine is CBv2NativeBlockEngine,
            deadlineProfile == nil, canSubmitWithNativeOwner(), !slotPostureClosed,
            continuous || unfinishedBootstrap || evidenceRefresh,
            !modelCalibration.closed, modelCalibration.task == nil, active.isEmpty, pendingSubmissionIDs.isEmpty,
            modelCalibration.nextAttempt.map({ now >= $0 }) ?? true,
            (!requireNominalPosture || calibrationPosturePermitsWork()),
            unfinishedBootstrap || performanceMeasurements.freshRate("isolated_prefill", now: now,
                maximumAge: ModelCalibrationPolicy.refreshAge) == nil
                || performanceMeasurements.freshRate("decode", now: now,
                    maximumAge: ModelCalibrationPolicy.refreshAge) == nil,
            let serviceBudget else { return false }
        let task = serviceBudget.idleCalibration.startIfIdle(isIdle: calibrationIdleTest(serviceBudget),
            onRetired: onRetired) { [weak self] in
            await self?.runModelCalibration(continuous: continuous, requireNominalPosture: requireNominalPosture,
                evidenceRefresh: evidenceRefresh)
        }
        guard let task else { return false }
        if evidenceRefresh { recordEvidenceProbe(at: now) }
        modelCalibration.task = task
        return true
    }

    /// Ends the streak, starts its interval and says so once per probe: the
    /// only record of the streak acting, which a deadline decision does not show.
    func recordEvidenceProbe(at now: ContinuousClock.Instant = .now) {
        let refusal = deadlineRefusalStreak.lastRefusal
        let rate = refusal.map { String(format: "%.0f", $0.tokensPerSecond) } ?? "?"
        let age = performanceMeasurements.observationAge("isolated_prefill", now: now)
            .map { String(format: "%.0f", WedgeMonitor.seconds($0)) } ?? "?"
        let anchor = calibratedIsolatedPrefillTps.map { String(format: "%.0f tok/s", $0) } ?? "none"
        Self.evidenceProbeLogger.info("""
            Deadline refusals: \(modelId) re-measures stale prefill evidence with one idle probe after \
            \(DeadlineRefusalStreak.threshold) refusals at \(rate) tok/s (evidence \(age) s old, \
            anchor \(anchor), last prompt \(refusal?.promptTokens ?? 0) tokens)
            """)
        deadlineRefusalStreak.recordProbe(at: now)
    }

    func runModelCalibration(continuous: Bool, requireNominalPosture: Bool = true,
        evidenceRefresh: Bool = false) async {
        modelCalibration.interrupted = false
        // Excluded first-use shapes precede the measured cells. Preemption
        // cancels this task, so the loop below stops and the session retries.
        if !continuous && !evidenceRefresh { await runShapeWarmupIfNeeded(requireNominalPosture: requireNominalPosture) }
        let cells = continuous
            ? (modelCalibration.bootstrapCompleted ? ModelCalibrationPolicy.maintenance
                : ModelCalibrationPolicy.bootstrap(maximumConcurrency: effectiveServingConcurrency))
            : evidenceRefresh ? ModelCalibrationPolicy.evidenceRefresh : ModelCalibrationPolicy.startup
        var succeeded = true
        for (index, cell) in cells.enumerated() {
            if Task.isCancelled || modelCalibration.interrupted || !canSubmitWithNativeOwner()
                || serviceBudget?.isIdle != true || (requireNominalPosture && !calibrationPosturePermitsWork()) {
                succeeded = false; break
            }
            guard cell.width <= effectiveServingConcurrency else { continue }
            guard ModelCalibrationPolicy.affordable(cell,
                prefill: performanceMeasurements.freshRate("isolated_prefill"),
                decode: performanceMeasurements.freshRate("decode")) else { continue }
            guard (advertisedContextTokens ?? Int.max) >= cell.promptTokens + cell.outputTokens else { continue }
            do {
                let tokens = try modelCalibrationPrompt(targetTokens: cell.promptTokens, variant: index)
                if await runModelCalibrationCell(cell, tokens: tokens,
                    requireNominalPosture: requireNominalPosture) == .failed { succeeded = false; break }
            } catch { succeeded = false; break }
        }
        let complete = succeeded && performanceMeasurements.freshRate("isolated_prefill") != nil
            && performanceMeasurements.freshRate("decode") != nil
        if complete { modelCalibration.bootstrapCompleted = true }
        let interrupted = Task.isCancelled || modelCalibration.interrupted
        // The first bootstrap gives deadline admission its isolated prefill
        // rate; preempted, it retries at the next idle gap, not after 30 s.
        // Evidence probes and native MiMo keep the backoff.
        let fastRetry = interrupted && !continuous && !evidenceRefresh && calibrationFastRetry
        let delay = fastRetry ? ModelCalibrationPolicy.fastRetryIdleGap
            : interrupted ? ModelCalibrationPolicy.interruptionBackoff
            : complete ? ModelCalibrationPolicy.refreshAge : ModelCalibrationPolicy.failureBackoff
        modelCalibration.nextAttempt = ContinuousClock.now.advanced(by: delay)
        modelCalibration.retryNeedsIdleGap = fastRetry
        modelCalibration.task = nil
        performanceUpdates?.notify()
    }

    /// `ModelCalibrationPolicy.fastRetry`, or a test's pin.
    var calibrationFastRetry: Bool {
        modelCalibration.fastRetryOverride ?? ModelCalibrationPolicy.fastRetry
    }

    /// The idle test a calibration or shape-warmup session starts on. A fast
    /// retry also needs the Mac idle for `fastRetryIdleGap`, so neither session
    /// starts between two requests of a burst.
    func calibrationIdleTest(_ serviceBudget: WholeMacServiceBudget) -> () -> Bool {
        let gap = modelCalibration.retryNeedsIdleGap ? ModelCalibrationPolicy.fastRetryIdleGap : nil
        return { gap.map { serviceBudget.isIdle(for: $0) } ?? serviceBudget.isIdle }
    }

    func cancelModelCalibration() -> Task<Void, Never>? {
        modelCalibration.closed = true
        let task = modelCalibration.task
        task?.cancel()
        return task
    }

    func stopModelCalibration() async {
        await cancelModelCalibration()?.value
    }
}
