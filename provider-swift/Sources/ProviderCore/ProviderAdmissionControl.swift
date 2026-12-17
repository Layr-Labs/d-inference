// Provider admission/backpressure/cancellation control.
//
// Default ON (`DARKBLOOM_PROVIDER_ADMISSION_CONTROL=0` disables). With the switch off
// no controller is created and the parent admission, cancellation and metrics
// paths are byte-for-byte unchanged.
//
// On, coordinator inference arrivals pass through one bounded admission ledger:
//   - arrival backpressure with hysteresis: once the waiting queue reaches the
//     high watermark, new coordinator work is refused on arrival with a
//     retryable capacity 429 `queue_full` and `retry_after_ms` until the queue
//     drains to the low watermark;
//   - hard caps on waiting requests and ciphertext bytes, stricter than the
//     parent `CoordinatorQueueBudget`;
//   - a queue wait deadline: a request still waiting for its FIFO turn after
//     `queueTimeout` is refused with the same retryable 429 + `retry_after_ms`
//     and its service reservation is released;
//   - prompt cancellation accounting: a coordinator cancel that arrives while
//     the request is still waiting frees its admission capacity immediately and
//     the request skips prompt preparation/model loading at its FIFO turn;
//   - low-cardinality Prometheus metrics (closed reason labels only).

import Foundation

/// Feature switch resolver for provider admission control.
public enum ProviderAdmissionControlPolicy {
    public static let environmentKey = "DARKBLOOM_PROVIDER_ADMISSION_CONTROL"

    /// Default ON: off words (`0`, `false`, `off`, `no`) restore the parent path.
    public static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return !["0", "false", "off", "no"].contains(raw)
    }
}

/// Tuning for the admission controller. The standard profile is stricter than
/// the parent coordinator queue budget (64 requests / 512 MiB) so a stalled
/// admission sheds with an explicit retry delay before filling that buffer.
public struct ProviderAdmissionControlConfiguration: Sendable, Equatable {
    public var requestLimit: Int
    public var byteLimit: Int
    public var highWatermarkRequests: Int
    public var lowWatermarkRequests: Int
    public var highWatermarkBytes: Int
    public var lowWatermarkBytes: Int
    public var queueTimeout: Duration
    public var retryAfterMs: Int64

    public init(
        requestLimit: Int = 32,
        byteLimit: Int = 256 << 20,
        highWatermarkRequests: Int = 24,
        lowWatermarkRequests: Int = 12,
        highWatermarkBytes: Int = 192 << 20,
        lowWatermarkBytes: Int = 96 << 20,
        queueTimeout: Duration = .seconds(15),
        retryAfterMs: Int64 = 1_500
    ) {
        self.requestLimit = max(1, requestLimit)
        self.byteLimit = max(0, byteLimit)
        self.highWatermarkRequests = max(1, min(highWatermarkRequests, self.requestLimit))
        self.lowWatermarkRequests = max(0, min(lowWatermarkRequests, self.highWatermarkRequests))
        self.highWatermarkBytes = max(0, min(highWatermarkBytes, self.byteLimit))
        self.lowWatermarkBytes = max(0, min(lowWatermarkBytes, self.highWatermarkBytes))
        self.queueTimeout = queueTimeout
        self.retryAfterMs = max(0, retryAfterMs)
    }

    public static let standard = ProviderAdmissionControlConfiguration()
}

public enum ProviderAdmissionShedReason: String, Sendable, Equatable, CaseIterable {
    case queueWatermark = "queue_watermark"
    case queueBudget = "queue_budget"
    case queueTimeout = "queue_timeout"
}

public enum ProviderAdmissionDecision: Sendable, Equatable {
    case admitted
    case shed(reason: ProviderAdmissionShedReason, retryAfterMs: Int64)
}

public enum ProviderAdmissionTicketState: Sendable, Equatable {
    case waiting
    case admitted
    case expired
    case cancelledWaiting
}

/// Point-in-time counter/gauge snapshot for local Prometheus rendering.
public struct ProviderAdmissionMetricsSnapshot: Sendable, Equatable {
    public var accepted: UInt64
    public var admitted: UInt64
    public var shedQueueWatermark: UInt64
    public var shedQueueBudget: UInt64
    public var shedQueueTimeout: UInt64
    public var cancelledWhileWaiting: UInt64
    public var waitingRequests: Int
    public var waitingBytes: Int
    public var backpressured: Bool
    public var waitCount: UInt64
    public var waitSumSeconds: Double
    /// Cumulative histogram counts: one per latency bound, then `+Inf`.
    public var waitBuckets: [UInt64]

    public init(
        accepted: UInt64 = 0,
        admitted: UInt64 = 0,
        shedQueueWatermark: UInt64 = 0,
        shedQueueBudget: UInt64 = 0,
        shedQueueTimeout: UInt64 = 0,
        cancelledWhileWaiting: UInt64 = 0,
        waitingRequests: Int = 0,
        waitingBytes: Int = 0,
        backpressured: Bool = false,
        waitCount: UInt64 = 0,
        waitSumSeconds: Double = 0,
        waitBuckets: [UInt64] = []
    ) {
        self.accepted = accepted
        self.admitted = admitted
        self.shedQueueWatermark = shedQueueWatermark
        self.shedQueueBudget = shedQueueBudget
        self.shedQueueTimeout = shedQueueTimeout
        self.cancelledWhileWaiting = cancelledWhileWaiting
        self.waitingRequests = waitingRequests
        self.waitingBytes = waitingBytes
        self.backpressured = backpressured
        self.waitCount = waitCount
        self.waitSumSeconds = waitSumSeconds
        self.waitBuckets = waitBuckets
    }
}

/// One admission ticket per coordinator request id, from arrival until its
/// admission handler returns. Thread-safe; all transitions happen under one
/// lock so capacity accounting and hysteresis see one consistent ledger.
public final class ProviderAdmissionController: @unchecked Sendable {
    private struct Ticket {
        let bytes: Int
        let arrivedAt: ContinuousClock.Instant
        var state: ProviderAdmissionTicketState
    }

    public let configuration: ProviderAdmissionControlConfiguration

    private let lock = NSLock()
    private var tickets: [String: Ticket] = [:]
    private var waitingRequests = 0
    private var waitingBytes = 0
    private var backpressured = false
    private var accepted: UInt64 = 0
    private var admitted: UInt64 = 0
    private var shedQueueWatermark: UInt64 = 0
    private var shedQueueBudget: UInt64 = 0
    private var shedQueueTimeout: UInt64 = 0
    private var cancelledWhileWaiting: UInt64 = 0
    private var waitCount: UInt64 = 0
    private var waitSumSeconds: Double = 0
    private var bucketCounts: [UInt64] = Array(
        repeating: 0, count: ProviderAdmissionPrometheusRenderer.latencyUpperBounds.count + 1)

    public init(configuration: ProviderAdmissionControlConfiguration = .standard) {
        self.configuration = configuration
    }

    /// Decide a new coordinator request on arrival. A duplicate request id that
    /// still holds any ticket (waiting, admitted, expired or cancelledWaiting)
    /// is refused with `queue_budget` rather than overwriting that ticket; the
    /// id can be used again after `finish`. On `.admitted` the caller owns the
    /// ticket until `beginHandler`, `markAdmitted`, `expireWaiting`,
    /// `cancelWaiting`, or `finish`.
    public func arrive(
        requestId: String,
        bytes: Int,
        now: ContinuousClock.Instant = .now
    ) -> ProviderAdmissionDecision {
        lock.withLock {
            let requestBytes = max(0, bytes)
            if tickets[requestId] != nil {
                shedQueueBudget &+= 1
                return .shed(reason: .queueBudget, retryAfterMs: configuration.retryAfterMs)
            }
            if backpressured {
                shedQueueWatermark &+= 1
                return .shed(reason: .queueWatermark, retryAfterMs: configuration.retryAfterMs)
            }
            let newCount = waitingRequests + 1
            let newBytes = Self.saturatingAdd(waitingBytes, requestBytes)
            if newCount > configuration.requestLimit || newBytes > configuration.byteLimit {
                shedQueueBudget &+= 1
                return .shed(reason: .queueBudget, retryAfterMs: configuration.retryAfterMs)
            }
            tickets[requestId] = Ticket(bytes: requestBytes, arrivedAt: now, state: .waiting)
            waitingRequests = newCount
            waitingBytes = newBytes
            accepted &+= 1
            updateBackpressureLocked()
            return .admitted
        }
    }

    /// Move a waiting ticket into the admission handler and record its wait.
    @discardableResult
    public func markAdmitted(
        requestId: String,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        lock.withLock {
            guard var ticket = tickets[requestId], ticket.state == .waiting else { return false }
            let seconds = Self.seconds(now - ticket.arrivedAt)
            recordWaitLocked(seconds)
            waitingRequests -= 1
            waitingBytes -= ticket.bytes
            ticket.state = .admitted
            tickets[requestId] = ticket
            admitted &+= 1
            updateBackpressureLocked()
            return true
        }
    }

    /// Atomically classify a request at its FIFO admission turn and, when it is
    /// still waiting, move it to admitted and record its wait. Returns nil when
    /// no ticket exists. Expiry/cancel and this call share one lock, so a ticket
    /// can never both be refused/expired and start its handler.
    public func beginHandler(
        requestId: String,
        now: ContinuousClock.Instant = .now
    ) -> ProviderAdmissionTicketState? {
        lock.withLock {
            guard var ticket = tickets[requestId] else { return nil }
            if ticket.state == .waiting {
                let seconds = Self.seconds(now - ticket.arrivedAt)
                recordWaitLocked(seconds)
                waitingRequests -= 1
                waitingBytes -= ticket.bytes
                ticket.state = .admitted
                tickets[requestId] = ticket
                admitted &+= 1
                updateBackpressureLocked()
            }
            return ticket.state
        }
    }

    /// Expire a still-waiting ticket at the queue deadline.
    @discardableResult
    public func expireWaiting(
        requestId: String,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        _ = now
        return lock.withLock {
            guard var ticket = tickets[requestId], ticket.state == .waiting else { return false }
            waitingRequests -= 1
            waitingBytes -= ticket.bytes
            ticket.state = .expired
            tickets[requestId] = ticket
            shedQueueTimeout &+= 1
            updateBackpressureLocked()
            return true
        }
    }

    /// A coordinator cancel arrived while the ticket was still waiting: its
    /// capacity is released now and its handler is skipped at its FIFO turn.
    @discardableResult
    public func cancelWaiting(
        requestId: String,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        _ = now
        return lock.withLock {
            guard var ticket = tickets[requestId], ticket.state == .waiting else { return false }
            waitingRequests -= 1
            waitingBytes -= ticket.bytes
            ticket.state = .cancelledWaiting
            tickets[requestId] = ticket
            cancelledWhileWaiting &+= 1
            updateBackpressureLocked()
            return true
        }
    }

    /// Connection lost: every still-waiting request is settled as cancelled so
    /// its FIFO turn releases its reservation instead of preparing the request.
    @discardableResult
    public func cancelAllWaiting() -> Int {
        lock.withLock {
            var cancelled = 0
            for (requestId, var ticket) in tickets where ticket.state == .waiting {
                ticket.state = .cancelledWaiting
                tickets[requestId] = ticket
                cancelled += 1
            }
            if cancelled > 0 {
                waitingRequests = 0
                waitingBytes = 0
                backpressured = false
                cancelledWhileWaiting &+= UInt64(cancelled)
            }
            return cancelled
        }
    }

    /// The parent queue budget refused a request this controller had accepted.
    @discardableResult
    public func abandonWaiting(
        requestId: String,
        reason: ProviderAdmissionShedReason = .queueBudget
    ) -> Bool {
        lock.withLock {
            guard let ticket = tickets[requestId], ticket.state == .waiting else { return false }
            waitingRequests -= 1
            waitingBytes -= ticket.bytes
            tickets.removeValue(forKey: requestId)
            switch reason {
            case .queueWatermark:
                shedQueueWatermark &+= 1
            case .queueBudget:
                shedQueueBudget &+= 1
            case .queueTimeout:
                shedQueueTimeout &+= 1
            }
            updateBackpressureLocked()
            return true
        }
    }

    /// Admission handler returned (or a settled ticket was skipped): drop the
    /// ticket. A waiting ticket removed here releases its capacity defensively.
    public func finish(requestId: String) {
        lock.withLock {
            guard let ticket = tickets.removeValue(forKey: requestId) else { return }
            if ticket.state == .waiting {
                waitingRequests -= 1
                waitingBytes -= ticket.bytes
                updateBackpressureLocked()
            }
        }
    }

    public func state(of requestId: String) -> ProviderAdmissionTicketState? {
        lock.withLock { tickets[requestId]?.state }
    }

    public func snapshot() -> ProviderAdmissionMetricsSnapshot {
        lock.withLock {
            var cumulative: [UInt64] = []
            cumulative.reserveCapacity(bucketCounts.count)
            var running: UInt64 = 0
            for count in bucketCounts {
                running &+= count
                cumulative.append(running)
            }
            return ProviderAdmissionMetricsSnapshot(
                accepted: accepted,
                admitted: admitted,
                shedQueueWatermark: shedQueueWatermark,
                shedQueueBudget: shedQueueBudget,
                shedQueueTimeout: shedQueueTimeout,
                cancelledWhileWaiting: cancelledWhileWaiting,
                waitingRequests: waitingRequests,
                waitingBytes: waitingBytes,
                backpressured: backpressured,
                waitCount: waitCount,
                waitSumSeconds: waitSumSeconds,
                waitBuckets: cumulative)
        }
    }

    private func updateBackpressureLocked() {
        if backpressured {
            if waitingRequests <= configuration.lowWatermarkRequests
                && waitingBytes <= configuration.lowWatermarkBytes
            {
                backpressured = false
            }
        } else if waitingRequests >= configuration.highWatermarkRequests
            || waitingBytes >= configuration.highWatermarkBytes
        {
            backpressured = true
        }
    }

    private func recordWaitLocked(_ seconds: Double) {
        waitCount &+= 1
        waitSumSeconds += seconds
        let bounds = ProviderAdmissionPrometheusRenderer.latencyUpperBounds
        let index = bounds.firstIndex(where: { seconds <= $0 }) ?? bounds.count
        bucketCounts[index] &+= 1
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        let value = Double(components.seconds) + Double(components.attoseconds) / 1e18
        return value.isFinite && value > 0 ? value : 0
    }

    private static func saturatingAdd(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(max(0, b))
        return overflow ? Int.max : max(0, sum)
    }
}

/// Prometheus text exposition for admission control metrics. Labels are closed
/// enum values only; no model, provider or request identifiers appear. A nil
/// snapshot renders the empty string so `/metrics` stays byte-identical with
/// the switch off.
public enum ProviderAdmissionPrometheusRenderer {
    public static let latencyUpperBounds: [Double] = [
        0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 15, 30,
    ]
    private static let latencyUpperBoundLabels: [String] = [
        "0.005", "0.01", "0.025", "0.05", "0.1", "0.25", "0.5", "1", "2.5", "5", "10", "15", "30",
    ]

    public static func render(_ snapshot: ProviderAdmissionMetricsSnapshot?) -> String {
        guard let snapshot else { return "" }
        var out = ""
        out += "# TYPE provider_admission_waiting_requests gauge\n"
        out += "provider_admission_waiting_requests \(snapshot.waitingRequests)\n"
        out += "# TYPE provider_admission_waiting_bytes gauge\n"
        out += "provider_admission_waiting_bytes \(snapshot.waitingBytes)\n"
        out += "# TYPE provider_admission_backpressure gauge\n"
        out += "provider_admission_backpressure \(snapshot.backpressured ? 1 : 0)\n"
        out += "# TYPE provider_admission_accepted_total counter\n"
        out += "provider_admission_accepted_total \(snapshot.accepted)\n"
        out += "# TYPE provider_admission_admitted_total counter\n"
        out += "provider_admission_admitted_total \(snapshot.admitted)\n"
        out += "# TYPE provider_admission_refused_total counter\n"
        out += "provider_admission_refused_total{reason=\"queue_watermark\"} \(snapshot.shedQueueWatermark)\n"
        out += "provider_admission_refused_total{reason=\"queue_budget\"} \(snapshot.shedQueueBudget)\n"
        out += "provider_admission_refused_total{reason=\"queue_timeout\"} \(snapshot.shedQueueTimeout)\n"
        out += "# TYPE provider_admission_cancelled_while_waiting_total counter\n"
        out += "provider_admission_cancelled_while_waiting_total \(snapshot.cancelledWhileWaiting)\n"
        out += "# TYPE provider_admission_admission_wait_seconds histogram\n"
        let buckets = latencyUpperBounds.count + 1
        for index in 0..<latencyUpperBounds.count {
            let count = index < snapshot.waitBuckets.count ? snapshot.waitBuckets[index] : 0
            out += "provider_admission_admission_wait_seconds_bucket{le=\"\(latencyUpperBoundLabels[index])\"} \(count)\n"
        }
        let infinityCount = snapshot.waitBuckets.count >= buckets
            ? snapshot.waitBuckets[buckets - 1] : snapshot.waitCount
        out += "provider_admission_admission_wait_seconds_bucket{le=\"+Inf\"} \(infinityCount)\n"
        out += "provider_admission_admission_wait_seconds_sum \(format(snapshot.waitSumSeconds))\n"
        out += "provider_admission_admission_wait_seconds_count \(snapshot.waitCount)\n"
        return out
    }

    private static func format(_ value: Double) -> String {
        let safe = value.isFinite && value >= 0 ? value : 0
        return String(format: "%.6f", safe)
    }
}
