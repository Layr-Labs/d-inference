// The bridge's provider-side prefill fairness gate (`ProviderSchedulingFairness`).

import Foundation

/// A queued fairness waiter whose first-content deadline elapsed before a permit was promoted.
private struct SchedulingFairnessDeadlineExpired: Error {}

extension EngineV2Bridge {
    struct SchedulingFairnessAcquisition: Sendable {
        let holdsLongPrefillPermit: Bool
        let stagedPendingProfile: Bool
    }

    /// Whether `submitTokenizedAttempt` shapes this submission with the optional fairness gate. The owner's local
    /// request, a loop-exit continuation taking its stopped row's place, internal calibration probes and
    /// `ProviderLoop.runClusterPairWarmup`'s task-local-marked canary bypass it. Caller-supplied request IDs do not
    /// choose a bypass. With the switch off (`schedulingFairness == nil`), this returns false and enters no gate
    /// state.
    func schedulingFairnessApplies(ownerRequest: Bool, id: String) -> Bool {
        guard schedulingFairness != nil, !slotPostureClosed, !ownerRequest,
              EngineAdmissionPriority.current == 0 else { return false }
        if modelCalibration.requests[id] != nil { return false }
        if Self.pairWarmupSubmission { return false }
        return true
    }

    /// A scheduler-prepared prompt parked at the gate must not hold its serving-width preparation share while it
    /// waits: the bridge releases that share under the submission's owner ID, so interactive and standard prompts
    /// can still prepare. A promoted submission later takes its ordinary service allowance, or is refused for
    /// capacity if the now-free width is occupied.
    func releaseSchedulingFairnessPreparationShare(id: String) {
        serviceBudget?.releasePreparation(ownerID: serviceOwnerPrefix + ":" + id)
    }

    /// Waits for this submission's turn under the gate. Returns whether it owns a long-prefill permit (released
    /// by its first token, terminal end, refusal or cancellation) and whether this call registered its pending
    /// profile for cancellation matching before the ordinary pending-submission path does.
    ///
    /// A queued submission parks in `schedulingFairnessWaiters`; a bridge cancel (`cancel`, `cancelIfOwned`), task
    /// cancellation, shutdown or its first-content deadline wakes it. A promoted waiter's continuation resumes
    /// without error and holds the long-prefill permit.
    func acquireSchedulingFairnessAdmission(
        id: String, promptTokens: Int, profile: RequestProfileBuilder?,
        deadline: FirstContentDeadline?, usageSignal: EngineV2RequestUsageSignal?
    ) async throws -> SchedulingFairnessAcquisition {
        guard var controller = schedulingFairness else {
            return SchedulingFairnessAcquisition(holdsLongPrefillPermit: false, stagedPendingProfile: false)
        }
        let admission = controller.requestAdmission(id: id, promptTokens: promptTokens)
        schedulingFairness = controller
        switch admission {
        case .bypass:
            return SchedulingFairnessAcquisition(holdsLongPrefillPermit: false, stagedPendingProfile: false)
        case .admittedLong:
            schedulingFairnessPromotedIDs.insert(id)
            return SchedulingFairnessAcquisition(holdsLongPrefillPermit: true, stagedPendingProfile: false)
        case .queued:
            schedulingFairnessWaitingIDs.insert(id)
            releaseSchedulingFairnessPreparationShare(id: id)
            var stagedPendingProfile = false
            if let profile, pendingProfiles[id] == nil {
                pendingProfiles[id] = profile
                stagedPendingProfile = true
            }
            if let deadline, deadline.remainingDuration() <= .zero {
                schedulingFairnessWaitingIDs.remove(id)
                if var current = schedulingFairness, current.isWaiting(id: id) {
                    _ = current.cancelWaiting(id: id)
                    schedulingFairness = current
                }
                if stagedPendingProfile { pendingProfiles.removeValue(forKey: id) }
                do { try checkBeforeServiceAdmission(deadline, profile: profile, usageSignal: usageSignal) }
                catch { throw error }
                throw PreContentDeadlineFailure.deadlineUnreachable
            }
            var deadlineTask: Task<Void, Never>?
            if let deadline {
                let remaining = deadline.remainingDuration()
                deadlineTask = Task { [weak self] in
                    do { try await Task.sleep(for: remaining) } catch { return }
                    await self?.expireSchedulingFairnessWaiter(id: id)
                }
            }
            defer { deadlineTask?.cancel() }
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        if schedulingFairnessWaitingIDs.contains(id) {
                            schedulingFairnessWaiters[id] = continuation
                        } else {
                            continuation.resume()
                        }
                    }
                } onCancel: { [weak self] in
                    Task { await self?.cancelSchedulingFairnessWaiter(id: id) }
                }
                schedulingFairnessWaitingIDs.remove(id)
                if pendingCancellationIDs.contains(id) || Task.isCancelled {
                    schedulingFairnessPromotedIDs.remove(id)
                    pendingCancellationIDs.remove(id)
                    pendingProfiles.removeValue(forKey: id)
                    recordCancelledBeforeGeneration(profile)
                    completeSchedulingFairnessPrefill(id: id)
                    throw CancellationError()
                }
                return SchedulingFairnessAcquisition(
                    holdsLongPrefillPermit: true, stagedPendingProfile: stagedPendingProfile)
            } catch {
                schedulingFairnessWaitingIDs.remove(id)
                schedulingFairnessPromotedIDs.remove(id)
                if let continuation = schedulingFairnessWaiters.removeValue(forKey: id) {
                    continuation.resume(throwing: CancellationError())
                }
                if var current = schedulingFairness, current.isWaiting(id: id) {
                    _ = current.cancelWaiting(id: id)
                    schedulingFairness = current
                }
                completeSchedulingFairnessPrefill(id: id)
                pendingCancellationIDs.remove(id)
                if stagedPendingProfile { pendingProfiles.removeValue(forKey: id) }
                if error is SchedulingFairnessDeadlineExpired, let deadline {
                    try? checkBeforeServiceAdmission(deadline, profile: profile, usageSignal: usageSignal)
                    throw PreContentDeadlineFailure.deadlineUnreachable
                }
                recordCancelledBeforeGeneration(profile)
                throw error
            }
        }
    }

    /// Wakes one queued waiter with cancellation. No-op unless `id` still waits at the gate; a request already
    /// promoted to a long-prefill permit is released by the submission path's own cancellation check.
    func cancelSchedulingFairnessWaiter(id: String) {
        guard schedulingFairnessWaitingIDs.remove(id) != nil else { return }
        if var controller = schedulingFairness {
            _ = controller.cancelWaiting(id: id)
            schedulingFairness = controller
        }
        schedulingFairnessWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    /// Wakes one queued waiter when its first-content deadline elapses, so it never sits past the budget it would
    /// have been refused against at the engine boundary.
    func expireSchedulingFairnessWaiter(id: String) {
        guard schedulingFairnessWaitingIDs.remove(id) != nil else { return }
        if var controller = schedulingFairness {
            _ = controller.cancelWaiting(id: id)
            schedulingFairness = controller
        }
        schedulingFairnessWaiters.removeValue(forKey: id)?.resume(throwing: SchedulingFairnessDeadlineExpired())
    }

    /// Releases a long-prefill permit and promotes queued FIFO waiters into the free slot(s), waking their
    /// continuations. Idempotent and a no-op for short, standard or unknown IDs.
    func completeSchedulingFairnessPrefill(id: String) {
        guard var controller = schedulingFairness else { return }
        var promoted = controller.finishLongPrefill(id: id)
        schedulingFairness = controller
        while !promoted.isEmpty {
            let next = promoted.removeFirst()
            schedulingFairnessWaitingIDs.remove(next)
            schedulingFairnessPromotedIDs.insert(next)
            if let continuation = schedulingFairnessWaiters.removeValue(forKey: next) {
                continuation.resume()
            } else {
                schedulingFairnessPromotedIDs.remove(next)
                if var current = schedulingFairness {
                    let more = current.finishLongPrefill(id: next)
                    schedulingFairness = current
                    promoted.append(contentsOf: more)
                }
            }
        }
    }

    /// Consumes a cancellation latched after the fairness gate admitted or promoted this long prompt but before the
    /// submission registered as pending/active. Records the same cancellation bookkeeping as the gate's own wait.
    func consumeSchedulingFairnessLateCancellation(
        id: String, deadline: FirstContentDeadline?, profile: RequestProfileBuilder?,
        usageSignal: EngineV2RequestUsageSignal?
    ) throws {
        guard Task.isCancelled || pendingCancellationIDs.contains(id) else { return }
        schedulingFairnessPromotedIDs.remove(id)
        pendingCancellationIDs.remove(id)
        pendingProfiles.removeValue(forKey: id)
        profile?.observeDeadlineDecision(.cancelled, deadline: deadline)
        recordCancelledBeforeGeneration(profile)
        usageSignal?.finalizeLookup(failure: .policy, fallbackTier: prefixCacheFallbackTier)
        throw CancellationError()
    }

    func cancelAllSchedulingFairnessWaiters() {
        for id in Array(schedulingFairnessWaitingIDs) {
            cancelSchedulingFairnessWaiter(id: id)
        }
    }

    /// Latches cancellation for every admitted/promoted long prompt that has not registered as pending/active yet.
    func cancelAllSchedulingFairnessPromoted() {
        for id in Array(schedulingFairnessPromotedIDs) {
            latchPendingCancel(id: id)
        }
    }

    func cancelAllSchedulingFairnessRequests() {
        cancelAllSchedulingFairnessWaiters()
        cancelAllSchedulingFairnessPromoted()
    }

    func _testSchedulingFairnessCounters() -> ProviderSchedulingFairness.Counters? {
        schedulingFairness?.counters
    }

    func _testSchedulingFairnessWaitingIDs() -> Set<String> {
        schedulingFairnessWaitingIDs
    }

    func _testSchedulingFairnessActiveLongPrefills() -> Set<String> {
        schedulingFairness?.activeLongPrefills ?? []
    }

    func _testSchedulingFairnessPromotedIDs() -> Set<String> {
        schedulingFairnessPromotedIDs
    }

    func _testSetSchedulingFairness(_ configuration: ProviderSchedulingFairness.Configuration?) {
        cancelAllSchedulingFairnessWaiters()
        schedulingFairness = configuration.map(ProviderSchedulingFairness.Controller.init(configuration:))
    }
}
