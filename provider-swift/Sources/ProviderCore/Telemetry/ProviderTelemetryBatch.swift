// Copyright © 2026 Eigen Labs.
@preconcurrency import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `DARKBLOOM_PROVIDER_TELEMETRY_BATCH`: default-on (`=0` disables), bounded, batched provider
/// diagnostics sink plus coalesced daemon-state snapshot writes.
///
/// The privacy-disabled `TelemetryClient` facade drops every event in
/// production, so the provider's engine-health, MTP-posture and OOM findings
/// have no durable bounded sink. Turning this switch on routes the allowlisted
/// diagnostic subset into aggregated, bounded-size NDJSON batches in an
/// owner-only local file (one write per flush window, never coordinator
/// traffic), and makes the daemon-state snapshot file change-only with a
/// bounded refresh. With the switch unset or off, all paths remain the parent
/// ones: the client discards events and every daemon-state write is performed.
public enum ProviderTelemetryBatch {
    public static let environmentKey = "DARKBLOOM_PROVIDER_TELEMETRY_BATCH"
    public static let flushIntervalSeconds: Double = 30
    public static let maxDistinctDiagnostics = 64
    public static let maxEventsPerBatch = 4096
    public static let maxFileBytes = 256 * 1024
    public static let retainedFileBytes = 128 * 1024
    public static let maxLabelLength = 64

    private static let offWords: Set<String> = ["0", "off", "false", "no"]

    public static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let raw = environment[environmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            !raw.isEmpty
        else { return true }
        return !offWords.contains(raw)
    }

    public static func defaultFileURL() -> URL {
        BuildEnvironment.current.installDirectory()
            .appendingPathComponent("provider-telemetry.jsonl")
    }

    /// Closed set of operational diagnostic kinds. Free-form `log`/`custom`
    /// events are never persisted.
    static let allowedKinds: Set<TelemetryKind> = [
        .panic, .httpError, .protocolError, .backendCrash, .attestationFailure,
        .inferenceError, .runtimeMismatch, .connectivity, .oom, .engineHealth,
    ]

    /// Fixed label allowlist: bounded enum/model/category keys only. Numeric
    /// measurements, messages, stacks, request/machine/account identifiers and
    /// arbitrary fields are deliberately never stored, keeping cardinality and
    /// privacy bounded at the batch writer.
    static let allowedLabelKeys: Set<String> = [
        "operation", "component", "backend", "kv_backend", "kv_quantization",
        "model", "error_class", "media_kind", "mtp_enabled", "mtp_active",
        "mtp_inactive_reason", "mtp_acceptance", "pressure", "detect_source",
        "reason", "cause", "action",
    ]

    public struct Bucket: Codable, Equatable, Sendable {
        public var kind: String
        public var severity: String
        public var labels: [String: String]
        public var count: Int
        public var firstSeenAt: Double
        public var lastSeenAt: Double
    }

    public struct Line: Codable, Equatable, Sendable {
        public var schema: Int
        public var version: String
        public var windowStart: Double
        public var windowEnd: Double
        public var events: Int
        public var overflowed: Int
        public var buckets: [Bucket]
    }

    struct Projection: Equatable, Sendable {
        let kind: String
        let severity: String
        let labels: [String: String]
        let canonicalKey: String

        init?(event: TelemetryEvent) {
            guard ProviderTelemetryBatch.allowedKinds.contains(event.kind) else { return nil }
            var labels: [String: String] = [:]
            if let fields = event.fields {
                for (key, value) in fields where ProviderTelemetryBatch.allowedLabelKeys.contains(key) {
                    if let text = ProviderTelemetryBatch.labelText(value) {
                        labels[key] = text
                    }
                }
            }
            self.kind = event.kind.rawValue
            self.severity = event.severity.rawValue
            self.labels = labels
            self.canonicalKey = Self.canonicalKey(kind: kind, severity: severity, labels: labels)
        }

        static func canonicalKey(kind: String, severity: String, labels: [String: String]) -> String {
            let pairs = labels.keys.sorted().map { "\($0)=\(labels[$0]!)" }.joined(separator: "\u{1f}")
            return "\(kind)\u{1e}\(severity)\u{1e}\(pairs)"
        }
    }

    static func labelText(_ value: AnyCodableValue) -> String? {
        switch value.value {
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= maxLabelLength else { return nil }
            guard trimmed.unicodeScalars.allSatisfy({ allowedLabelScalars.contains($0) }) else { return nil }
            return trimmed
        case let bool as Bool:
            return bool ? "true" : "false"
        default:
            return nil
        }
    }

    private static let allowedLabelScalars: Set<Unicode.Scalar> = {
        var scalars = Set<Unicode.Scalar>()
        for scalar in Unicode.Scalar("a").value...Unicode.Scalar("z").value { scalars.insert(Unicode.Scalar(scalar)!) }
        for scalar in Unicode.Scalar("A").value...Unicode.Scalar("Z").value { scalars.insert(Unicode.Scalar(scalar)!) }
        for scalar in Unicode.Scalar("0").value...Unicode.Scalar("9").value { scalars.insert(Unicode.Scalar(scalar)!) }
        for scalar in "._:-".unicodeScalars { scalars.insert(scalar) }
        return scalars
    }()
}

/// Pure in-memory aggregation core. Deterministic with an injected clock, so
/// tests and the benchmark drive every threshold without sleeps or I/O.
struct ProviderTelemetryBatchAccumulator {
    private(set) var buckets: [String: ProviderTelemetryBatch.Bucket] = [:]
    private(set) var overflowed = 0
    private(set) var totalEvents = 0
    private(set) var windowStart: Double?

    let maxDistinct: Int
    let maxEvents: Int

    init(
        maxDistinct: Int = ProviderTelemetryBatch.maxDistinctDiagnostics,
        maxEvents: Int = ProviderTelemetryBatch.maxEventsPerBatch
    ) {
        self.maxDistinct = maxDistinct
        self.maxEvents = maxEvents
    }

    /// Records one event at `now` (epoch seconds). Returns true when the
    /// caller should flush the current batch.
    mutating func record(_ event: TelemetryEvent, now: Double) -> Bool {
        guard let projection = ProviderTelemetryBatch.Projection(event: event) else { return false }
        if windowStart == nil { windowStart = now }
        if var existing = buckets[projection.canonicalKey] {
            existing.count += 1
            existing.lastSeenAt = max(existing.lastSeenAt, now)
            buckets[projection.canonicalKey] = existing
        } else if buckets.count < maxDistinct {
            buckets[projection.canonicalKey] = ProviderTelemetryBatch.Bucket(
                kind: projection.kind,
                severity: projection.severity,
                labels: projection.labels,
                count: 1,
                firstSeenAt: now,
                lastSeenAt: now)
        } else {
            overflowed += 1
        }
        totalEvents += 1
        return totalEvents >= maxEvents
    }

    mutating func takeBatch(now: Double) -> ProviderTelemetryBatch.Line? {
        guard totalEvents > 0 else { return nil }
        let start = windowStart ?? now
        let sorted = buckets.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            let left = ProviderTelemetryBatch.Projection.canonicalKey(
                kind: lhs.kind, severity: lhs.severity, labels: lhs.labels)
            let right = ProviderTelemetryBatch.Projection.canonicalKey(
                kind: rhs.kind, severity: rhs.severity, labels: rhs.labels)
            return left < right
        }
        let line = ProviderTelemetryBatch.Line(
            schema: 1,
            version: ProviderCore.version,
            windowStart: start,
            windowEnd: max(now, start),
            events: totalEvents,
            overflowed: overflowed,
            buckets: sorted)
        buckets.removeAll(keepingCapacity: true)
        overflowed = 0
        totalEvents = 0
        windowStart = nil
        return line
    }
}

/// Owner-only, size-bounded NDJSON batch writer. One `append` writes one whole
/// batch line; when the file exceeds `maxFileBytes` it compacts to the newest
/// complete lines within `retainedBytes` via one atomic replacement.
struct ProviderTelemetryBatchWriter: Sendable {
    let url: URL
    let maxFileBytes: Int
    let retainedBytes: Int

    init(
        url: URL = ProviderTelemetryBatch.defaultFileURL(),
        maxFileBytes: Int = ProviderTelemetryBatch.maxFileBytes,
        retainedBytes: Int = ProviderTelemetryBatch.retainedFileBytes
    ) {
        self.url = url
        self.maxFileBytes = maxFileBytes
        self.retainedBytes = max(retainedBytes, 1)
    }

    @discardableResult
    func append(_ line: Data) -> Bool {
        guard !line.isEmpty, line.count + 1 <= maxFileBytes else { return false }
        let directory = url.deletingLastPathComponent()
        guard ensureDirectory(directory) else { return false }
        let path = url.path
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid() else {
            close(fd)
            return false
        }
        if status.st_mode & 0o077 != 0 {
            _ = fchmod(fd, 0o600)
            guard fstat(fd, &status) == 0 else {
                close(fd)
                return false
            }
        }
        var payload = line
        payload.append(0x0A)
        let previousSize = Int64(status.st_size)
        let written = writeAll(fd, payload)
        close(fd)
        guard written else { return false }
        if previousSize + Int64(payload.count) > Int64(maxFileBytes) {
            return compact(directory: directory)
        }
        return true
    }

    private func ensureDirectory(_ directory: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { return false }
        } else {
            do {
                try fm.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch {
                return false
            }
        }
        var status = stat()
        guard lstat(directory.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
              status.st_uid == getuid() else { return false }
        return true
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base + offset, raw.count - offset)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }

    private func compact(directory: URL) -> Bool {
        let readFD = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard readFD >= 0 else { return false }
        var status = stat()
        guard fstat(readFD, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == getuid(), status.st_size >= 0,
              status.st_size <= off_t(maxFileBytes + 64 * 1024) else {
            close(readFD)
            return false
        }
        let capacity = Int(status.st_size)
        var bytes = [UInt8](repeating: 0, count: capacity)
        var read = 0
        while read < capacity {
            let n = Darwin.read(readFD, &bytes[read], capacity - read)
            if n < 0 {
                if errno == EINTR { continue }
                close(readFD)
                return false
            }
            if n == 0 { break }
            read += n
        }
        close(readFD)
        let data = Data(bytes.prefix(read))
        let rawLines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
        var kept: [Data] = []
        var keptBytes = 0
        for rawLine in rawLines.reversed() {
            let lineBytes = rawLine.count + 1
            if keptBytes + lineBytes > retainedBytes, !kept.isEmpty { break }
            let line = Data(rawLine)
            guard (try? JSONSerialization.jsonObject(with: line)) != nil else { continue }
            kept.append(line)
            keptBytes += lineBytes
        }
        guard !kept.isEmpty else { return true }
        var output = Data()
        output.reserveCapacity(keptBytes)
        for line in kept.reversed() {
            output.append(line)
            output.append(0x0A)
        }
        let temporary = directory.appendingPathComponent(".provider-telemetry-\(UUID().uuidString)")
        let writeFD = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard writeFD >= 0 else { return false }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let ok = writeAll(writeFD, output)
        close(writeFD)
        guard ok else { return false }
        return rename(temporary.path, url.path) == 0
    }
}

/// Asynchronous batched sink. Projection/aggregation and flush encoding run on
/// its own serial queue so inference and coordinator actors only enqueue a
/// lightweight copy; file I/O never runs on an inference actor.
final class ProviderTelemetryBatchSink: @unchecked Sendable {
    private let queue: DispatchQueue
    private var accumulator: ProviderTelemetryBatchAccumulator
    private let writer: @Sendable (Data) -> Bool
    private let clock: @Sendable () -> Double
    private let flushInterval: TimeInterval
    private var timer: DispatchSourceTimer?
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(
        url: URL = ProviderTelemetryBatch.defaultFileURL(),
        maxDistinct: Int = ProviderTelemetryBatch.maxDistinctDiagnostics,
        maxEvents: Int = ProviderTelemetryBatch.maxEventsPerBatch,
        flushInterval: TimeInterval = ProviderTelemetryBatch.flushIntervalSeconds,
        clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        writer: (@Sendable (Data) -> Bool)? = nil,
        scheduleTimer: Bool = true
    ) {
        self.queue = DispatchQueue(label: "dev.darkbloom.provider-telemetry-batch")
        self.accumulator = ProviderTelemetryBatchAccumulator(maxDistinct: maxDistinct, maxEvents: maxEvents)
        let batchWriter = ProviderTelemetryBatchWriter(url: url)
        self.writer = writer ?? { batchWriter.append($0) }
        self.clock = clock
        self.flushInterval = flushInterval
        if scheduleTimer, flushInterval > 0 {
            startTimer()
        }
    }

    deinit {
        timer?.cancel()
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let seconds = flushInterval
        timer.schedule(deadline: .now() + seconds, repeating: seconds)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.flushOnQueue(now: self.clock())
        }
        self.timer = timer
        timer.resume()
    }

    func emit(_ event: TelemetryEvent) {
        queue.async { [weak self] in
            guard let self else { return }
            let now = self.clock()
            if self.accumulator.record(event, now: now) {
                self.flushOnQueue(now: now)
            }
        }
    }

    /// Drains every queued emit and writes the pending batch (if any).
    func flush() {
        queue.sync {
            flushOnQueue(now: clock())
        }
    }

    /// Cancels the periodic timer and flushes the pending batch synchronously.
    func shutdown() {
        queue.sync {
            timer?.cancel()
            timer = nil
            flushOnQueue(now: clock())
        }
    }

    private func flushOnQueue(now: Double) {
        guard let line = accumulator.takeBatch(now: now) else { return }
        guard let data = try? encoder.encode(line) else { return }
        _ = writer(data)
    }
}

/// Default-on change-only gate (`DARKBLOOM_PROVIDER_TELEMETRY_BATCH=0` disables) for the provider daemon-state snapshot file
/// (`ProviderLoop.writeDaemonState`). The capacity tick rewrites the snapshot
/// every half heartbeat interval even when only `writtenAt` changed. With the
/// switch on, an unchanged snapshot is skipped until `refreshSeconds` elapses,
/// while any other field change writes immediately. 7 s stays below the
/// tightest reader staleness floor (10 s) and reduces idle atomic rewrites by
/// 3x at the production 2.5 s capacity cadence.
struct ProviderTelemetryDaemonStateGate: Sendable {
    static let refreshSeconds: Double = 7
    private(set) var enabled: Bool
    private let refresh: Double
    private var lastState: DaemonState?

    init(
        enabled: Bool = ProviderTelemetryBatch.isEnabled(),
        refreshSeconds: Double = ProviderTelemetryDaemonStateGate.refreshSeconds
    ) {
        self.enabled = enabled
        self.refresh = max(0, refreshSeconds)
    }

    mutating func shouldWrite(_ state: DaemonState) -> Bool {
        guard enabled else { return true }
        if let lastState, Self.isFresh(now: state.writtenAt, since: lastState.writtenAt, refresh: refresh) {
            var unchanged = state
            unchanged.writtenAt = lastState.writtenAt
            if unchanged == lastState { return false }
        }
        lastState = state
        return true
    }

    mutating func writeFailed() {
        lastState = nil
    }

    private static func isFresh(now: Double, since: Double, refresh: Double) -> Bool {
        now >= since && now - since < refresh
    }
}
