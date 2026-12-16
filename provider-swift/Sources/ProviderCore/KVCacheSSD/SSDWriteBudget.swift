import CryptoKit
import Darwin
import Foundation

/// Typed reason a root-wide SSD write-budget admission was refused. The
/// coordinator-facing donation outcome stays the fixed `write_rate_limited`
/// value; these reasons feed provider-local bounded metrics only.
enum SSDWriteBudgetDenialReason: String, CaseIterable, Sendable, Equatable, Hashable {
    case admitted
    case tokenBucketExhausted = "token_bucket_exhausted"
    case priorityLimited = "priority_limited"
    case ledgerCapExhausted = "ledger_cap_exhausted"
    case ledgerContended = "ledger_contended"
    case ledgerUnavailable = "ledger_unavailable"
}

/// Which bound refused a complete-checkpoint write queue admission while the
/// queued-byte cap is configured.
enum SSDCompleteWriteQueueRefusalLimit: String, CaseIterable, Sendable, Equatable, Hashable {
    case jobs
    case bytes
}

/// Process-lifetime counters for SSD write-budget admission outcomes. Only
/// fixed low-cardinality labels and counts are retained; no root, path, model
/// or request identity is stored.
final class SSDWriteAdmissionMetrics: @unchecked Sendable {
    static let shared = SSDWriteAdmissionMetrics()

    private let lock = NSLock()
    private var counts: [SSDWriteBudgetDenialReason: UInt64] = [:]
    private var completeWriteQueueRefusals: [SSDCompleteWriteQueueRefusalLimit: UInt64] = [:]
    private var completeWriteQueueConfigured = false

    func record(_ reason: SSDWriteBudgetDenialReason, count: UInt64 = 1) {
        lock.withLock {
            let current = counts[reason, default: 0]
            counts[reason] = current > .max - count ? .max : current + count
        }
    }

    func snapshot() -> [SSDWriteBudgetDenialReason: UInt64] {
        lock.withLock { counts }
    }

    /// Latches that a complete-checkpoint store configured the queued-byte
    /// cap, so the queue-refusal metric family appears only when opted in.
    /// With the cap off the Prometheus output stays byte-identical to parent.
    func markCompleteWriteQueueConfigured() {
        lock.withLock { completeWriteQueueConfigured = true }
    }

    /// Records one refusal of the optional complete-checkpoint queued-byte
    /// cap, split by the fixed `jobs`/`bytes` limit that refused.
    func recordCompleteWriteQueueRefusal(_ limit: SSDCompleteWriteQueueRefusalLimit, count: UInt64 = 1) {
        lock.withLock {
            completeWriteQueueConfigured = true
            let current = completeWriteQueueRefusals[limit, default: 0]
            completeWriteQueueRefusals[limit] = current > .max - count ? .max : current + count
        }
    }

    func completeWriteQueueRefusalSnapshot() -> [SSDCompleteWriteQueueRefusalLimit: UInt64] {
        lock.withLock { completeWriteQueueRefusals }
    }

    func reset() {
        lock.withLock {
            counts.removeAll(keepingCapacity: true)
            completeWriteQueueRefusals.removeAll(keepingCapacity: true)
            completeWriteQueueConfigured = false
        }
    }

    var prometheusMetrics: String {
        let snapshot = snapshot()
        var text = "# HELP darkbloom_ssd_write_budget_admissions_total SSD write-budget admission outcomes by fixed reason.\n"
        text += "# TYPE darkbloom_ssd_write_budget_admissions_total counter\n"
        for reason in SSDWriteBudgetDenialReason.allCases {
            text += "darkbloom_ssd_write_budget_admissions_total{reason=\"\(reason.rawValue)\"} \(snapshot[reason] ?? 0)\n"
        }
        text += lock.withLock { () -> String in
            guard completeWriteQueueConfigured else { return "" }
            var text = "# HELP darkbloom_ssd_complete_write_queue_refusals_total Complete-checkpoint write-queue refusals by fixed limit while the queued-byte cap is configured.\n"
            text += "# TYPE darkbloom_ssd_complete_write_queue_refusals_total counter\n"
            for limit in SSDCompleteWriteQueueRefusalLimit.allCases {
                text += "darkbloom_ssd_complete_write_queue_refusals_total{limit=\"\(limit.rawValue)\"} \(completeWriteQueueRefusals[limit] ?? 0)\n"
            }
            return text
        }
        return text
    }
}

/// Root-wide endurance reservations, independent of scheduling/priority tokens.
/// The caller creates the dedicated root and handles the cap == 0 opt-out.
/// A reservation is durable before admission and is never refunded on write failure.
final class SSDWriteBudget: Sendable {
    enum AdmissionOutcome: Sendable, Equatable {
        case admitted
        case budgetExhausted
        case contended
        case unavailable
    }

    private static let fileName = ".write-budget"
    private static let bucketCount = 25
    private static let recordBytes = (2 + bucketCount) * 8 + 32
    private let root: URL
    var rootURL: URL { root }
    private let rootDevice: dev_t
    private let rootInode: ino_t
    private let ledgerDevice: dev_t
    private let ledgerInode: ino_t

    private enum Failure: Error {
        case unsafePath, unavailable, corrupt
    }

    init(root: URL) throws {
        self.root = root
        let directory = try Self.openRoot(root)
        defer { close(directory) }
        var rootInfo = stat()
        guard fstat(directory, &rootInfo) == 0 else { throw Failure.unavailable }
        rootDevice = rootInfo.st_dev
        rootInode = rootInfo.st_ino
        var fd = openat(
            directory, Self.fileName,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK,
            S_IRUSR | S_IWUSR)
        let created = fd >= 0
        if fd < 0, errno == EEXIST {
            fd = openat(
                directory, Self.fileName, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        try Self.verify(fd, directory: directory)
        var ledgerInfo = stat()
        guard fstat(fd, &ledgerInfo) == 0 else { throw Failure.unavailable }
        ledgerDevice = ledgerInfo.st_dev
        ledgerInode = ledgerInfo.st_ino
        if created {
            try Self.write([1, 0] + Array(repeating: 0, count: Self.bucketCount), to: fd)
        }
        // Also complete a creator's directory sync if it died before doing so.
        guard fsync(directory) == 0, fcntl(fd, F_FULLFSYNC) == 0 else {
            throw Failure.unavailable
        }
        // Existing ledgers are validated at admission, not construction. A busy
        // or damaged ledger stops writes without disabling cache reads.
    }

    /// Advisory checks never change the ledger. Contention and all I/O or
    /// integrity failures deny admission; neither threads nor processes wait
    /// for another reservation's flush. Actual disk I/O is still synchronous.
    func admit(bytes: Int, capBytesPerDay: Int, now: Double, consume: Bool) -> Bool {
        admitDetailed(bytes: bytes, capBytesPerDay: capBytesPerDay, now: now, consume: consume) == .admitted
    }

    /// Typed admission result for provider-local denial metrics. Denials record
    /// one fixed reason label; admissions are counted by the rate limiter at
    /// the outermost decision so advisory and authoritative checks do not
    /// double-count.
    func admitDetailed(bytes: Int, capBytesPerDay: Int, now: Double, consume: Bool) -> AdmissionOutcome {
        let outcome = admitOutcome(bytes: bytes, capBytesPerDay: capBytesPerDay, now: now, consume: consume)
        switch outcome {
        case .admitted:
            break
        case .budgetExhausted:
            SSDWriteAdmissionMetrics.shared.record(.ledgerCapExhausted)
        case .contended:
            SSDWriteAdmissionMetrics.shared.record(.ledgerContended)
        case .unavailable:
            SSDWriteAdmissionMetrics.shared.record(.ledgerUnavailable)
        }
        return outcome
    }

    private func admitOutcome(bytes: Int, capBytesPerDay: Int, now: Double, consume: Bool) -> AdmissionOutcome {
        let hour = (now / 3_600).rounded(.down)
        guard bytes >= 0, capBytesPerDay > 0, now.isFinite, now >= 0,
            hour < Double(UInt64.max)
        else { return .unavailable }
        do {
            let directory = try Self.openRoot(root)
            defer { close(directory) }
            var rootInfo = stat()
            guard fstat(directory, &rootInfo) == 0,
                rootInfo.st_dev == rootDevice, rootInfo.st_ino == rootInode else { return .unavailable }
            // A separate open description per call is essential: flock on a
            // shared descriptor would not exclude concurrent calls on one instance.
            let fd = openat(
                directory, Self.fileName, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return .unavailable }
            defer { close(fd) }
            var ledgerInfo = stat()
            guard fstat(fd, &ledgerInfo) == 0,
                ledgerInfo.st_dev == ledgerDevice, ledgerInfo.st_ino == ledgerInode else { return .unavailable }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                return (errno == EWOULDBLOCK || errno == EAGAIN) ? .contended : .unavailable
            }
            defer { flock(fd, LOCK_UN) }
            try Self.verify(fd, directory: directory)
            var record = try Self.read(fd)
            let currentHour = max(UInt64(hour), record[1])
            let elapsed = Int(min(currentHour - record[1], UInt64(Self.bucketCount)))
            if elapsed > 0 {
                record = [1, currentHour] + Array(record.dropFirst(2 + elapsed))
                    + Array(repeating: 0, count: elapsed)
            }
            // Keep the entire oldest overlapping hour: no write expires before
            // 24 hours, at the cost of up to one extra hour of conservatism.
            let total = record.dropFirst(2).reduce(UInt64(0), +)
            let cap = UInt64(capBytesPerDay)
            guard total <= cap, UInt64(bytes) <= cap - total else { return .budgetExhausted }
            if consume, bytes > 0 {
                record[record.count - 1] += UInt64(bytes)
                try Self.verify(fd, directory: directory)
                try Self.write(record, to: fd)
                try Self.verify(fd, directory: directory)
            }
            return .admitted
        } catch {
            return .unavailable
        }
    }

    private static func read(_ fd: Int32) throws -> [UInt64] {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.unavailable }
        guard info.st_size == recordBytes else { throw Failure.corrupt }
        var data = Data(count: recordBytes)
        let count = data.withUnsafeMutableBytes {
            pread(fd, $0.baseAddress, $0.count, 0)
        }
        guard count == recordBytes else { throw Failure.unavailable }
        let payload = data.prefix(recordBytes - 32)
        guard Data(SHA256.hash(data: payload)) == data.suffix(32) else {
            throw Failure.corrupt
        }
        let record: [UInt64] = payload.withUnsafeBytes { buffer in
            stride(from: 0, to: payload.count, by: 8).map {
                UInt64(littleEndian: buffer.loadUnaligned(fromByteOffset: $0, as: UInt64.self))
            }
        }
        guard record[0] == 1 else { throw Failure.corrupt }
        var total: UInt64 = 0
        for bytes in record.dropFirst(2) {
            guard bytes <= UInt64(Int.max) - total else { throw Failure.corrupt }
            total += bytes
        }
        return record
    }

    private static func write(_ record: [UInt64], to fd: Int32) throws {
        var data = Data()
        for var word in record.map({ $0.littleEndian }) {
            withUnsafeBytes(of: &word) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: SHA256.hash(data: data))
        // Keep the inode stable for flock. A torn in-place write fails checksum
        // validation permanently, never silently replenishing the allowance.
        let count = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        guard count == data.count, fcntl(fd, F_FULLFSYNC) == 0 else {
            throw Failure.unavailable
        }
    }

    private static func verify(_ fd: Int32, directory: Int32) throws {
        var opened = stat()
        var live = stat()
        guard fstat(fd, &opened) == 0,
            fstatat(directory, fileName, &live, AT_SYMLINK_NOFOLLOW) == 0,
            (opened.st_mode & S_IFMT) == S_IFREG, opened.st_nlink == 1,
            (live.st_mode & S_IFMT) == S_IFREG, live.st_nlink == 1,
            opened.st_dev == live.st_dev, opened.st_ino == live.st_ino
        else { throw Failure.unsafePath }
    }

    private static func openRoot(_ root: URL) throws -> Int32 {
        var path = root.path
        guard root.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw Failure.unsafePath
        }
        // Only macOS's system aliases are normalized, never user-controlled links.
        if path == "/var" || path.hasPrefix("/var/")
            || path == "/tmp" || path.hasPrefix("/tmp/")
        {
            path = "/private" + path
        }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        do {
            for component in path.split(separator: "/") {
                guard component != ".", component != ".." else { throw Failure.unsafePath }
                let next = openat(
                    fd, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw Failure.unsafePath }
                close(fd)
                fd = next
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }
}
