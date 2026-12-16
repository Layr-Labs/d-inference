import Foundation

/// Thread-safe holder for the optional admission controller and its expiry
/// timers, so the serve-loop hot path can check the switch without an actor
/// hop. With the switch off `current` is nil and no timer or controller exists.
final class ProviderAdmissionControlGate: @unchecked Sendable {
    private let lock = NSLock()
    private var controller: ProviderAdmissionController?
    private var expiryTasks: [String: Task<Void, Never>] = [:]

    init() {
        if ProviderAdmissionControlPolicy.isEnabled() {
            controller = ProviderAdmissionController()
        }
    }

    var current: ProviderAdmissionController? {
        lock.withLock { controller }
    }

    func setController(_ newController: ProviderAdmissionController?) {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            controller = newController
            let current = Array(expiryTasks.values)
            expiryTasks.removeAll()
            return current
        }
        for task in tasks { task.cancel() }
    }

    func scheduleExpiry(
        requestId: String,
        timeout: Duration,
        fire: @escaping @Sendable () async -> Void
    ) {
        expiryTasksRemove(requestId)
        let task = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await fire()
        }
        let replaced = lock.withLock { () -> Task<Void, Never>? in
            let old = expiryTasks[requestId]
            expiryTasks[requestId] = task
            return old
        }
        replaced?.cancel()
    }

    func cancelExpiry(requestId: String) {
        expiryTasksRemove(requestId)
    }

    func finishExpiry(requestId: String) {
        expiryTasksRemove(requestId)
    }

    func cancelAllExpiries() {
        let tasks = lock.withLock { () -> [Task<Void, Never>] in
            let current = Array(expiryTasks.values)
            expiryTasks.removeAll()
            return current
        }
        for task in tasks { task.cancel() }
    }

    private func expiryTasksRemove(_ requestId: String) {
        let task = lock.withLock { expiryTasks.removeValue(forKey: requestId) }
        task?.cancel()
    }
}

/// Provider admission/backpressure/cancellation integration.
///
/// Every entry point is a no-op when the gate has no controller (the switch
/// DARKBLOOM_PROVIDER_ADMISSION_CONTROL is off), so the parent admission,
/// cancellation and metrics paths stay byte-for-byte unchanged.
extension ProviderLoop {
    /// Test seam: install (or remove) a controller with custom tuning.
    internal func configureAdmissionControlForTesting(_ configuration: ProviderAdmissionControlConfiguration?) {
        admissionControlGate.setController(
            configuration.map { ProviderAdmissionController(configuration: $0) })
    }

    internal func admissionControlStateForTesting(_ requestId: String) -> ProviderAdmissionTicketState? {
        admissionControlGate.current?.state(of: requestId)
    }

    internal func admissionMetricsSampleForLocal() -> ProviderAdmissionMetricsSnapshot? {
        admissionControlGate.current?.snapshot()
    }

    /// Arrival gate. Returns true when admission control refused the request
    /// (the retryable 429 terminal and reservation release were sent), so the
    /// caller must not queue the event. With the switch off returns false.
    internal func rejectCoordinatorRequestIfAdmissionControlRefuses(
        requestId: String,
        bytes: Int,
        profile: RequestProfileBuilder,
        serviceReservationID: String?,
        send: SendHandle
    ) -> Bool {
        guard let controller = admissionControlGate.current else { return false }
        switch controller.arrive(requestId: requestId, bytes: bytes) {
        case .shed(let reason, let retryAfterMs):
            sendAdmissionControlRefusal(
                requestId: requestId, reason: reason, retryAfterMs: retryAfterMs,
                profile: profile, serviceReservationID: serviceReservationID, send: send)
            return true
        case .admitted:
            scheduleAdmissionControlExpiry(
                requestId: requestId, profile: profile,
                serviceReservationID: serviceReservationID, send: send)
            return false
        }
    }

    /// The parent queue budget refused a request the controller had accepted.
    internal func abandonAdmissionControlTicketIfParentRefuses(requestId: String) {
        guard let controller = admissionControlGate.current else { return }
        admissionControlGate.cancelExpiry(requestId: requestId)
        controller.abandonWaiting(requestId: requestId, reason: .queueBudget)
    }

    /// A coordinator cancel arrived: release a still-waiting ticket's capacity
    /// now. The parent cancel routing still runs unchanged.
    @discardableResult
    internal nonisolated func cancelWaitingAdmissionControl(requestId: String) -> Bool {
        guard let controller = admissionControlGate.current,
              controller.cancelWaiting(requestId: requestId)
        else { return false }
        admissionControlGate.cancelExpiry(requestId: requestId)
        return true
    }

    /// Disconnect: settle all waiting tickets as cancelled so their FIFO turns
    /// release reservations and skip prompt preparation/model loading.
    internal nonisolated func cancelAllWaitingAdmissionControl() {
        guard let controller = admissionControlGate.current else { return }
        admissionControlGate.cancelAllExpiries()
        _ = controller.cancelAllWaiting()
    }

    /// Before running the parent handler at the request's FIFO turn. Returns
    /// true when the request was settled while waiting (expired or cancelled):
    /// the caller must skip handleInferenceRequest. A live waiting ticket is
    /// moved to admitted and its wait recorded; nil controller runs parent.
    internal nonisolated func settleAdmissionControlBeforeHandler(
        requestId: String,
        serviceReservationID: String?,
        send: SendHandle
    ) -> Bool {
        guard let controller = admissionControlGate.current else { return false }
        switch controller.state(of: requestId) {
        case .waiting:
            admissionControlGate.cancelExpiry(requestId: requestId)
            _ = controller.markAdmitted(requestId: requestId)
            return false
        case .expired:
            admissionControlGate.finishExpiry(requestId: requestId)
            controller.finish(requestId: requestId)
            return true
        case .cancelledWaiting:
            admissionControlGate.finishExpiry(requestId: requestId)
            controller.finish(requestId: requestId)
            if let id = ServiceReservationLifetime.normalizedID(serviceReservationID) {
                send.send(.serviceReservationReleased(serviceReservationID: id))
            }
            logger.info("Skipping inference request \(requestId): settled while waiting for admission")
            return true
        case .admitted, .none:
            return false
        }
    }

    /// The parent admission handler returned: drop the ticket and its timer.
    internal nonisolated func finishAdmissionControlTicket(requestId: String) {
        admissionControlGate.cancelExpiry(requestId: requestId)
        admissionControlGate.current?.finish(requestId: requestId)
    }

    /// Fires after the queue deadline for a ticket that is still waiting.
    internal nonisolated func expireAdmissionControlTicket(
        requestId: String,
        profile: RequestProfileBuilder,
        serviceReservationID: String?,
        send: SendHandle
    ) {
        admissionControlGate.finishExpiry(requestId: requestId)
        guard let controller = admissionControlGate.current,
              controller.expireWaiting(requestId: requestId)
        else { return }
        sendAdmissionControlRefusal(
            requestId: requestId, reason: .queueTimeout,
            retryAfterMs: controller.configuration.retryAfterMs,
            profile: profile, serviceReservationID: serviceReservationID, send: send)
    }

    private nonisolated func scheduleAdmissionControlExpiry(
        requestId: String,
        profile: RequestProfileBuilder,
        serviceReservationID: String?,
        send: SendHandle
    ) {
        guard let controller = admissionControlGate.current else { return }
        let timeout = controller.configuration.queueTimeout
        let me = self
        admissionControlGate.scheduleExpiry(requestId: requestId, timeout: timeout) {
            me.expireAdmissionControlTicket(
                requestId: requestId, profile: profile,
                serviceReservationID: serviceReservationID, send: send)
        }
    }

    private nonisolated func sendAdmissionControlRefusal(
        requestId: String,
        reason: ProviderAdmissionShedReason,
        retryAfterMs: Int64,
        profile: RequestProfileBuilder,
        serviceReservationID: String?,
        send: SendHandle
    ) {
        let failure = InferenceFailure(
            code: .capacity,
            statusCode: 429,
            errorReason: .queueFull,
            feasibleAfterMs: retryAfterMs,
            retryAfterMs: retryAfterMs)
        send.send(.inferenceError(requestId: requestId, failure: failure, profile: profile))
        if let id = ServiceReservationLifetime.normalizedID(serviceReservationID) {
            send.send(.serviceReservationReleased(serviceReservationID: id))
        }
        logger.warning("Refusing inference request \(requestId): admission control \(reason.rawValue) retry_after_ms=\(retryAfterMs)")
    }
}
