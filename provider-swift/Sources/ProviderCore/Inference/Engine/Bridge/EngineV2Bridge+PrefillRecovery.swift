import Foundation
import MLXLMCommon

extension EngineV2Bridge {
    var supportsPrefillRecoveryRetirement: Bool {
        ownedEngine is CBv2NativeBlockEngine || tracksNativeShutdown
    }

    func isolatedPrefillEvidenceExpired(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let expiration = performanceMeasurements.rateExpiration("isolated_prefill") else { return false }
        return now > expiration
    }

    /// GLM-5.3-Flash and native MiMo bridges: a short prompt never lowers the
    /// prefill estimate (`NativePrefillEvidence`). Other native block engines
    /// keep the previous estimator; a reviewed deadline profile keeps its own envelope.
    var nativePrefillEvidenceApplies: Bool {
        admissionFixes && nativePrefillEvidence && supportsPrefillRecoveryRetirement && deadlineProfile == nil
            && (isGLM5NextManaged || nativeTransactionID != nil)
    }

    /// Ordinary (non-native-block) CBv2 engines (Gemma 4 26B, Inkling 2 Mini,
    /// etc.): a sub-calibration cold prompt (`< 512` tokens) stays in its
    /// prompt-size workload bucket and never lowers the published prefill
    /// estimate.
    var shortColdPrefillFilterApplies: Bool {
        admissionFixes && shortColdPrefillFilter && !supportsPrefillRecoveryRetirement && deadlineProfile == nil
    }

    /// No counted sample yet reads as expired: the first one starts the estimate.
    func nativeRateEvidenceExpired(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let nativeRateEvidenceAt else { return true }
        return now - nativeRateEvidenceAt > EnginePerformanceMeasurements.freshness
    }

    /// An ordinary engine has no recovery probe of its own: a full streak of
    /// refusals that stale evidence explains asks for one idle-calibration
    /// probe while that evidence is still expired.
    func staleEvidenceProbeDue(at now: ContinuousClock.Instant = .now) -> Bool {
        admissionFixes && refusalProbe && !supportsPrefillRecoveryRetirement && deadlineProfile == nil
            && deadlineRefusalStreak.permitsEvidenceProbe(at: now) && isolatedPrefillEvidenceExpired(at: now)
    }

    /// A due probe at nominal posture also needs AC power: the probe is
    /// optional, so unlike the startup calibration it never runs on battery,
    /// Low Power Mode or not. The power source is read only once one is due.
    func evidenceProbePermitted(requireNominalPosture: Bool, at now: ContinuousClock.Instant = .now) -> Bool {
        staleEvidenceProbeDue(at: now) && (!requireNominalPosture || evidenceProbeOnACPower())
    }

    /// Recovery is deliberately smaller than ordinary serving. A busy Mac,
    /// media request or large prompt still requires the normal projection.
    /// Under `NativePrefillEvidence` a calibrated Mac takes the normal
    /// projection too: idle at nominal posture its floor already admits such a
    /// prompt, and a recovery sample could only raise its estimate.
    func canRecoverPrefillEvidence(promptTokens: Int, maxOutputTokens: Int, deadline: FirstContentDeadline?,
        isMultimodal: Bool, at now: ContinuousClock.Instant = .now) -> Bool {
        !(nativePrefillEvidenceApplies && calibratedIsolatedPrefillTps != nil) &&
            supportsPrefillRecoveryRetirement && prefillDeadlineMode == .enforce && prefillDeadlineProjectionEnabled &&
            (deadline?.remainingDuration(now: now) ?? .zero) > .zero &&
            deadlineProfile == nil && !isMultimodal && promptTokens > 0 && maxOutputTokens > 0 &&
            promptTokens <= PrefillEvidenceRecovery.maximumPromptTokens &&
            isolatedPrefillEvidenceExpired(at: now) && prefillEvidenceRecovery.available(at: now)
    }

    func submitPrefillEvidenceRecovery(_ request: CBv2Request, requestID: String,
        deadline: FirstContentDeadline?) throws
        -> (events: AsyncStream<CBv2Event>, retirement: CBv2RequestRetirement) {
        guard let serviceBudget, let guardValue = prefillEvidenceRecovery.evidenceGuard,
            let submitted = try serviceBudget.withExclusiveEvidence(
                ownerID: serviceOwnerPrefix + ":" + requestID, guardValue: guardValue, submit: {
                    try deadline?.check()
                    let submitted: (events: AsyncStream<CBv2Event>, retirement: CBv2RequestRetirement)
                    if let native = ownedEngine as? CBv2NativeBlockEngine {
                        submitted = try native.submitWithRetirement(request)
                    } else if let native = ownedEngine as? EngineV2,
                        native.nativeShutdownExecutionContractID != nil {
                        submitted = try native.submitWithNativeRetirement(request)
                    } else { throw PreContentDeadlineFailure.deadlineUnreachable }
                    prefillEvidenceRecovery.admit(requestID)
                    return submitted
                }) else { throw PreContentDeadlineFailure.deadlineUnreachable }
        return submitted
    }
}
