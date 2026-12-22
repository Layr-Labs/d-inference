// Deadline checks and ownership of pre-submit reservations.

import Foundation
import MLXLMCommon
import ProviderCoreFoundation

/// One-way handoff flag shared by submit defers and the detached retirement
/// owner. Once claimed, the submit path must leave provider/engine IDs and
/// resource reservations intact for that owner to release exactly once.
final class EngineV2RetirementTransfer: @unchecked Sendable {
    private let lock = NSLock()
    private var transferred = false

    func claim() -> Bool {
        lock.withLock {
            guard !transferred else { return false }
            transferred = true
            return true
        }
    }

    var isClaimed: Bool {
        lock.withLock { transferred }
    }
}

extension EngineV2Bridge {
    /// Build the caller-owned policy passed into the engine's atomic
    /// projection. This runs immediately before submission, after every SSD
    /// and shared-KV suspension. The absolute monotonic instant is carried
    /// unchanged; only the engine queue reads "now" for the final verdict.
    func firstTokenDeadlineAdmission(
        deadline: FirstContentDeadline?,
        isMultimodal: Bool,
        requestID: String? = nil, promptTokens: Int = 0, promptWork: PromptWork? = nil
    ) -> CBv2FirstTokenDeadlineAdmission? {
        guard !isMultimodal else { return nil }
        var ignored: DeadlinePrefillRateSource?
        return targetFirstTokenDeadlineAdmission(
            deadline: deadline, requestID: requestID,
            promptTokens: promptTokens, promptWork: promptWork, source: &ignored)
    }

    /// Only the opaque SDK seal plus this bridge's real published native
    /// profile can make already-prepared causal media target-projectable.
    /// Raw/other media retain the legacy refusal/bypass policy. The SDK still
    /// revalidates the seal's exact engine, generation, owner and one-shot use.
    func firstTokenDeadlineAdmission(
        deadline: FirstContentDeadline?,
        multimodal: CBv2MultimodalInput?,
        requestID: String? = nil, promptTokens: Int = 0, promptWork: PromptWork? = nil,
        nativeMediaEvidence: NativeMediaRateEvidence? = nil
    ) throws -> CBv2FirstTokenDeadlineAdmission? {
        var ignored: DeadlinePrefillRateSource?
        return try firstTokenDeadlineAdmission(deadline: deadline, multimodal: multimodal,
            requestID: requestID, promptTokens: promptTokens, promptWork: promptWork,
            nativeMediaEvidence: nativeMediaEvidence, prefillRateSource: &ignored)
    }

    /// As above, also naming the rule that set the prefill rate
    /// (`DeadlinePrefillRateSource`, the deadline decision's
    /// `prefill_rate_source`). Diagnostic only: the admission is unchanged.
    func firstTokenDeadlineAdmission(
        deadline: FirstContentDeadline?,
        multimodal: CBv2MultimodalInput?,
        requestID: String? = nil, promptTokens: Int = 0, promptWork: PromptWork? = nil,
        nativeMediaEvidence: NativeMediaRateEvidence? = nil,
        prefillRateSource: inout DeadlinePrefillRateSource?
    ) throws -> CBv2FirstTokenDeadlineAdmission? {
        prefillRateSource = nil
        guard prefillDeadlineMode == .enforce, prefillDeadlineProjectionEnabled,
            deadline != nil else { return nil }
        guard let multimodal else {
            return targetFirstTokenDeadlineAdmission(deadline: deadline, requestID: requestID,
                promptTokens: promptTokens, promptWork: promptWork, source: &prefillRateSource)
        }
        guard multimodal.nativeMediaToken != nil, multimodal.attention == .causal,
              multimodal.positionState == nil, multimodal.deepstackEmbeddings == nil else { return nil }
        // A stale/foreign/missing capability is an actual veto, never a nil
        // fallback to ordinary submission after identifying a native seal.
        _ = try nativeMiMoDecodedMediaBinding()
        return targetFirstTokenDeadlineAdmission(deadline: deadline, requestID: requestID,
            promptTokens: promptTokens, promptWork: promptWork, nativeMedia: true,
            nativeMediaEvidence: nativeMediaEvidence, source: &prefillRateSource)
    }

    private func targetFirstTokenDeadlineAdmission(
        deadline: FirstContentDeadline?,
        requestID: String?, promptTokens: Int, promptWork: PromptWork?, nativeMedia: Bool = false,
        nativeMediaEvidence: NativeMediaRateEvidence? = nil,
        source: inout DeadlinePrefillRateSource?
    ) -> CBv2FirstTokenDeadlineAdmission? {
        source = nil
        guard prefillDeadlineMode == .enforce,
            prefillDeadlineProjectionEnabled,
            let deadline
        else {
            return nil
        }

        // Use observed phase rates directly. The engine still prices its
        // actual queue/cache work against the original absolute deadline;
        // optional reviewed calibration supplies only measured error bounds.
        let expired = supportsPrefillRecoveryRetirement && isolatedPrefillEvidenceExpired()
        if expired, let requestID, prefillEvidenceRecovery.owner == requestID,
            prefillEvidenceRecovery.evidenceGuard?.isValid == true {
            // One bounded idle exploration uses the existing unmeasured-rate
            // path, retaining absolute expiry, physical capacity and retirement.
            // Never present a fabricated hardware/fleet rate as local evidence.
            source = .unavailable
            return nil
        }
        var prefillRate = isolatedPrefillEwmaInitialized
            && isolatedPrefillTpsEwma.isFinite && isolatedPrefillTpsEwma > 0
            ? isolatedPrefillTpsEwma : nil
        var rateSource: DeadlinePrefillRateSource? = prefillRate == nil ? nil : .isolatedAverage
        let native = nativePrefillEvidenceApplies
        if admissionFixes, !supportsPrefillRecoveryRetirement {
            // Ordinary engines have no recovery probe: a contended sample must
            // not lock admission until restart. The anchor bounds only the
            // aggregate; the fresh prompt-size bucket below may still tighten it.
            let resolved = IsolatedPrefillAdmissionRate.resolveWithSource(
                observed: prefillRate, anchor: calibratedIsolatedPrefillTps,
                evidenceAge: performanceMeasurements.observationAge("isolated_prefill"),
                macIdle: macIdle(except: requestID),
                nominalPosture: calibrationPosturePermitsWork())
            prefillRate = resolved.rate
            rateSource = resolved.source
        } else if native {
            prefillRate = NativePrefillEvidence.resolve(
                observed: prefillRate, anchor: calibratedIsolatedPrefillTps,
                evidenceAge: nativeRateEvidenceAt.map { max(.zero, ContinuousClock.now - $0) },
                macIdle: macIdle(except: requestID),
                nominalPosture: calibrationPosturePermitsWork())
            rateSource = prefillRate == nil ? nil : .native
        }
        if promptTokens > 0, !(native || shortColdPrefillFilterApplies) || NativePrefillEvidence.bucketTightens(promptTokens: promptTokens),
            let shapeRate = performanceMeasurements.freshIsolatedPrefillRate(promptTokens: promptTokens) {
            if prefillRate.map({ shapeRate < $0 }) ?? true { rateSource = .bucket }
            prefillRate = prefillRate.map { min($0, shapeRate) } ?? shapeRate
        }
        let calibration = requestID.flatMap {
            calibratedDeadlinePolicy(requestID: $0, promptTokens: promptTokens, promptWork: promptWork)
        }
        if prefillRate == nil, calibration == nil, !nativeMedia, contendedPrefillAdmission, admissionFixes,
            !supportsPrefillRecoveryRetirement, !native {
            // No isolated rate yet on an ordinary engine (lazy load, or a burst
            // from load on): price a request on a busy Mac at the contended
            // rate rather than queue it unprojected (`ContendedPrefillAdmission`).
            prefillRate = ContendedPrefillAdmission.rate(
                contended: performanceMeasurements.freshRate("contended_prefill"),
                macIdle: macIdle(except: requestID))
            if prefillRate != nil { rateSource = .contended }
            // The contended-rate floor (`DeadlineRateFloor`): only LIFTS the contended rate found
            // above; no contended rate, no lift. The slot has no isolated rate
            // and no anchor here, so a reference can only be a remembered (`floor`)
            // or shipped (`fleet_floor`) one; the shipped one is the one fleet reference admission
            // reads, and only as this floor.
            if deadlineRateFloor, let contended = prefillRate,
                let lifted = deadlineRateFloorLift(contended: contended, promptTokens: promptTokens) {
                prefillRate = lifted.rate
                rateSource = lifted.source
            }
        }
        guard prefillRate != nil || calibration != nil || nativeMedia else {
            source = .unavailable
            return nil
        }
        source = calibration != nil ? .calibrated : (rateSource ?? (nativeMedia ? .native : .unavailable))
        // The decode EWMA is a per-request rate: charge one measured step per
        // projected batch step, not every row's tokens. Before its first
        // sample, requests decoding here now give the rate.
        let perRequestRate = ewmaInitialized && observedDecodeTpsEwma.isFinite && observedDecodeTpsEwma > 0
            ? observedDecodeTpsEwma : nil
        let decode = DeadlineAdmissionFixes.decodeCharge(
            perRequestRate: perRequestRate,
            measuredStep: observedDecodeStep, enabled: admissionFixes, calibrated: calibration != nil,
            liveRate: admissionFixes && perRequestRate == nil && calibration == nil ? liveDecodeCadence() : nil)

        return CBv2FirstTokenDeadlineAdmission(
            deadline: deadline.instant,
            conservativePrefillTokensPerSecond: prefillRate,
            conservativeDecodeTokensPerSecond: decode.rate,
            calibration: calibration,
            nativeTargetPrefill: nativeMedia
                ? nativeMediaDeadlinePolicy(requestID: requestID, promptTokens: promptTokens,
                    evidence: nativeMediaEvidence) : nil,
            decodeRateShape: decode.shape)
    }

    /// The fewest tokens after its first emission a decoding request needs
    /// before its cadence prices deadline admission.
    static let minimumLiveDecodeTokens = 8

    /// The slowest delivered cadence among requests decoding on this slot now:
    /// tokens after the first emission over the time since the first token,
    /// as `recordFinish` measures a delivered rate. nil when no request has
    /// `minimumLiveDecodeTokens` yet. Waiting between tokens only lowers it.
    func liveDecodeCadence(now: ContinuousClock.Instant = .now) -> Double? {
        active.values.compactMap { state -> Double? in
            let tokens = state.completionTokens - state.firstEmissionTokens
            guard let firstTokenAt = state.firstTokenAt, tokens >= Self.minimumLiveDecodeTokens else { return nil }
            let seconds = WedgeMonitor.seconds(now - firstTokenAt)
            let rate = Double(tokens) / seconds
            return seconds > 0 && rate.isFinite && rate > 0 ? rate : nil
        }.min()
    }

    /// `DeadlineRateFloor.lift` for this slot: the same-band contended cell,
    /// then this Mac's own reference (`floor`), else the shipped one (`fleet_floor`).
    func deadlineRateFloorLift(contended: Double, promptTokens: Int)
        -> (rate: Double, source: DeadlinePrefillRateSource)? {
        let context = deadlineRateFloorContext
        let own = context.store.flatMap { store in deadlineRateFloorIdentity.flatMap { store.reference(for: $0) } }
        return DeadlineRateFloor.lift(contended: contended,
            sameBand: promptTokens > 0
                ? performanceMeasurements.freshContendedPrefillRate(promptTokens: promptTokens,
                    minimumRun: DeadlineRateFloor.minimumSameBandRun)
                : nil,
            ownReference: own,
            fleetReference: own == nil
                ? context.fleetReference(modelID: modelId, artifact: promptWorkIdentity?.modelArtifactHash)
                : nil)
    }

    /// Nothing but `requestID` occupies this engine and, through the shared
    /// service budget, no other model's request or device activity holds the Mac.
    private func macIdle(except requestID: String?) -> Bool {
        guard active.isEmpty, pendingSubmissionIDs.allSatisfy({ $0 == requestID }) else { return false }
        return serviceBudget?.isIdle(except: requestID.map { serviceOwnerPrefix + ":" + $0 }) ?? true
    }

    /// Count a refusal toward `deadlineRefusalStreak` only when stale isolated
    /// prefill evidence explains it: an ordinary engine on an idle Mac priced
    /// nothing but this request's own prompt, from an aggregate older than
    /// `EnginePerformanceMeasurements.freshness` that no fresh prompt-size
    /// bucket tightened and, with a calibration anchor, below that anchor; and
    /// the request still had `DeadlineRefusalStreak.minimumRemainingBudget`.
    /// Queue or decode work, a reviewed calibration, native media, fail-closed
    /// (unbounded) projections, a fresh rate and a late retry are refusals a
    /// new prefill measurement would not change.
    func recordDeadlineRefusal(requestID: String, promptTokens: Int, deadline: FirstContentDeadline?,
        policy: CBv2FirstTokenDeadlineAdmission, work: CBv2FirstTokenProjectedWork) {
        guard admissionFixes, refusalProbe, !supportsPrefillRecoveryRetirement,
            policy.calibration == nil, policy.nativeTargetPrefill == nil,
            case .bounded(let projected, _) = work, projected.decodeTokens == 0,
            let rate = policy.conservativePrefillTokensPerSecond,
            rate < (calibratedIsolatedPrefillTps ?? .infinity),
            isolatedPrefillEvidenceExpired(),
            performanceMeasurements.freshIsolatedPrefillRate(promptTokens: promptTokens) == nil,
            let deadline, deadline.remainingDuration() >= DeadlineRefusalStreak.minimumRemainingBudget,
            macIdle(except: requestID)
        else { return }
        deadlineRefusalStreak.recordRefusal(tokensPerSecond: rate, promptTokens: promptTokens)
    }

    /// Move post-commit cancellation cleanup out of the cancelling task. The
    /// retained IDs block provider- and engine-ID reuse while the background
    /// owner holds every pre-submit reservation through actual engine
    /// retirement. A permanent engine wedge therefore retains capacity (safe)
    /// without synchronously deadlocking cancellation.
    func transferPreSubmitRetirement(
        _ transfer: EngineV2RetirementTransfer,
        requestID: String,
        engineID: CBv2RequestID,
        stream: AsyncStream<CBv2Event>,
        retirement: CBv2RequestRetirement,
        prefillReceipt: EnginePrefillReceipt,
        sharedKVReserved: Bool,
        prefixCacheReceiptID: CBv2RequestID?,
        ssdStaged: Bool,
        readyReceiptRegistered: Bool,
        usageSignal: EngineV2RequestUsageSignal?,
        failure: PrefixCacheLookupFailureClass
    ) {
        guard transfer.claim() else { return }
        prefillReceipt.retainUntilRetirement()
        let bridge = self
        let nativeTaskID = tracksNativeShutdown ? UUID() : nil
        let task = Task {
            // Admission can commit and generate tokens before submit resumes.
            // No active row or client pump exists on this path, so this owner
            // reconciles work without publishing output or billable usage.
            let completion = await Self.transferredGenerationWork(in: stream)
            await retirement.wait()
            prefillReceipt.endAfterRetirement()
            withExtendedLifetime(stream) {}
            await bridge.completeTransferredPreSubmitRetirement(
                requestID: requestID,
                engineID: engineID,
                prefillReceipt: prefillReceipt,
                completion: completion,
                sharedKVReserved: sharedKVReserved,
                prefixCacheReceiptID: prefixCacheReceiptID,
                ssdStaged: ssdStaged,
                readyReceiptRegistered: readyReceiptRegistered,
                usageSignal: usageSignal,
                failure: failure)
            if let nativeTaskID { await bridge.clearNativeTransferredRetirement(nativeTaskID) }
        }
        if let nativeTaskID {
            nativeTransferredRetirementTasks[nativeTaskID] = task
            if nativeShutdownClosed { nativeShutdownTasks.append(task) }
        }
    }

    private func clearNativeTransferredRetirement(_ id: UUID) {
        nativeTransferredRetirementTasks.removeValue(forKey: id)
    }

    private func completeTransferredPreSubmitRetirement(
        requestID: String,
        engineID: CBv2RequestID,
        prefillReceipt: EnginePrefillReceipt,
        completion: Int,
        sharedKVReserved: Bool,
        prefixCacheReceiptID: CBv2RequestID?,
        ssdStaged: Bool,
        readyReceiptRegistered: Bool,
        usageSignal: EngineV2RequestUsageSignal?,
        failure: PrefixCacheLookupFailureClass
    ) async {
        consumePrefillReceipt(id: requestID, receipt: prefillReceipt)
        recordGenerationWork(completion: completion, requestID: requestID)
        await releasePreSubmitResources(
            requestID: requestID,
            sharedKVReserved: sharedKVReserved,
            prefixCacheReceiptID: prefixCacheReceiptID,
            ssdStaged: ssdStaged,
            readyReceiptRegistered: readyReceiptRegistered,
            usageSignal: usageSignal,
            failure: failure)
        releaseServiceAllowance(requestID: requestID)
        pendingSubmissionIDs.remove(requestID)
        pendingCancellationIDs.remove(requestID)
        pendingProfiles.removeValue(forKey: requestID)
        pendingEngineIDs.remove(engineID)
        if active[requestID] == nil, idMap[requestID] == engineID {
            idMap.removeValue(forKey: requestID)
        }
        noteOwnerMemoryReleased()
    }

    /// Calibration retirement happens before pending profiles or resource
    /// ownership exist. Preserve the ordinary refusal diagnostics here too.
    func checkBeforeServiceAdmission(
        _ deadline: FirstContentDeadline?,
        profile: RequestProfileBuilder?,
        usageSignal: EngineV2RequestUsageSignal?
    ) throws {
        do {
            try Task.checkCancellation()
            try deadline?.check()
        } catch is CancellationError {
            profile?.observeDeadlineDecision(.cancelled, deadline: deadline)
            recordCancelledBeforeGeneration(profile)
            usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
            throw CancellationError()
        } catch let failure as PreContentDeadlineFailure {
            profile?.observeDeadlineDecision(.expiredBeforeSubmit, deadline: deadline)
            usageSignal?.finalizeLookup(failure: .capacity, fallbackTier: prefixCacheFallbackTier)
            throw failure
        }
    }

    /// Enforce absolute expiry independently from projection mode and balance
    /// every resource acquired before this boundary.
    func checkFirstContentDeadline(
        _ deadline: FirstContentDeadline?,
        requestID: String,
        sharedKVReserved: Bool,
        prefixCacheReceiptID: CBv2RequestID?,
        ssdStaged: Bool,
        readyReceiptRegistered: Bool,
        usageSignal: EngineV2RequestUsageSignal?
    ) async throws {
        if pendingCancellationIDs.contains(requestID) {
            pendingProfiles[requestID]?.observeDeadlineDecision(.cancelled, deadline: deadline)
            // Refused before the engine ever sees the row: nothing was
            // generated after the cancel, so the profile records an explicit
            // `tokens_after_cancel = 0` (baseline seeded by `latchPendingCancel`).
            recordCancelledBeforeGeneration(pendingProfiles[requestID])
            await releasePreSubmitResources(
                requestID: requestID,
                sharedKVReserved: sharedKVReserved,
                prefixCacheReceiptID: prefixCacheReceiptID,
                ssdStaged: ssdStaged,
                readyReceiptRegistered: readyReceiptRegistered,
                usageSignal: usageSignal,
                failure: .policy)
            throw CancellationError()
        }
        do {
            try deadline?.check()
        } catch let failure as PreContentDeadlineFailure {
            pendingProfiles[requestID]?.observeDeadlineDecision(
                .expiredBeforeSubmit, deadline: deadline)
            await releasePreSubmitResources(
                requestID: requestID,
                sharedKVReserved: sharedKVReserved,
                prefixCacheReceiptID: prefixCacheReceiptID,
                ssdStaged: ssdStaged,
                readyReceiptRegistered: readyReceiptRegistered,
                usageSignal: usageSignal,
                failure: .capacity)
            throw failure
        }
    }

    /// Balance every provider-owned resource acquired before engine
    /// submission. Engine-owned prefix/KV state is released atomically by the
    /// deadline API before it returns a rejection.
    func releasePreSubmitResources(
        requestID: String,
        sharedKVReserved: Bool,
        prefixCacheReceiptID: CBv2RequestID?,
        ssdStaged: Bool,
        readyReceiptRegistered: Bool,
        usageSignal: EngineV2RequestUsageSignal?,
        failure: PrefixCacheLookupFailureClass
    ) async {
        if sharedKVReserved {
            await kvBudget?.release(requestID: requestID)
        }
        if let prefixCacheReceiptID {
            residentPrefixCacheEvidence?.discard(receiptID: prefixCacheReceiptID)
            if ssdStaged {
                await abandonPrefixStaging(requestID: prefixCacheReceiptID)
            }
            if readyReceiptRegistered {
                discardPrefixReadyReceipt(requestID: prefixCacheReceiptID)
            }
        }
        usageSignal?.finalizeLookup(
            failure: failure,
            fallbackTier: prefixCacheFallbackTier)
    }

    func reserveSharedRequestBytes(
        budget: GlobalKVCacheBudget, requestID: String, tokenCount: Int,
        nativeBytes: Int? = nil,
        profile: RequestProfileBuilder? = nil
    ) async -> Bool {
        guard let total = nativeBytes ?? requestReservationBytes(tokenCount: tokenCount), total > 0 else {
            return false
        }
        // Profiler `kv_reserve_us`: the shared-budget actor hop (accumulates
        // across the SSD-abandon retry).
        let reserveStart = SuspendingClock.now
        let reserved = await budget.reserveBytes(requestID: requestID, bytes: UInt64(total))
        profile?.markDuration(.kvReserve, start: reserveStart)
        return reserved
    }

    func requestReservationBytes(tokenCount: Int) -> Int? {
        guard tokenCount >= 0 else { return nil }
        let targetRate = max(0, kvBytesPerToken - auxiliaryBytesPerToken)
        let (targetBytes, targetOverflow) = targetRate.multipliedReportingOverflow(
            by: tokenCount)
        let (paddedTokens, paddingOverflow) = tokenCount.addingReportingOverflow(
            auxiliaryTokenAllocationPadding)
        guard !targetOverflow, !paddingOverflow else { return nil }
        let auxiliaryTokens: Int
        if auxiliaryBytesPerToken == 0 || paddedTokens == 0 {
            auxiliaryTokens = 0
        } else {
            let (bumped, bumpOverflow) = paddedTokens.addingReportingOverflow(
                auxiliaryTokenGranularity - 1)
            guard !bumpOverflow else { return nil }
            auxiliaryTokens = (bumped / auxiliaryTokenGranularity)
                * auxiliaryTokenGranularity
        }
        let (auxiliaryBytes, auxiliaryOverflow) = auxiliaryBytesPerToken
            .multipliedReportingOverflow(by: auxiliaryTokens)
        guard !auxiliaryOverflow else { return nil }
        let (variableBytes, variableOverflow) = targetBytes.addingReportingOverflow(
            auxiliaryBytes)
        let (total, totalOverflow) = variableBytes.addingReportingOverflow(fixedRequestBytes)
        return variableOverflow || totalOverflow ? nil : total
    }

    func maximumRequestOverheadBytes() -> Int? {
        let (extraAuxiliaryTokens, tokenOverflow) = (auxiliaryTokenGranularity - 1)
            .addingReportingOverflow(auxiliaryTokenAllocationPadding)
        guard !tokenOverflow else { return nil }
        let (auxiliaryOverhead, auxiliaryOverflow) = auxiliaryBytesPerToken
            .multipliedReportingOverflow(by: max(0, extraAuxiliaryTokens))
        let (total, totalOverflow) = fixedRequestBytes.addingReportingOverflow(
            auxiliaryOverhead)
        return auxiliaryOverflow || totalOverflow ? nil : total
    }
}
