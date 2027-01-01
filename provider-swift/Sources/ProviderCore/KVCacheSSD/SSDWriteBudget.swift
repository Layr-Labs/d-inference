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

/// Process-lifetime counters for SSD write-budget admission outcomes. Only
/// fixed low-cardinality labels and counts are retained; no root, path, model
/// or request identity is stored.
final class SSDWriteAdmissionMetrics: @unchecked Sendable {
    static let shared = SSDWriteAdmissionMetrics()

    private let lock = NSLock()
    private var counts: [SSDWriteBudgetDenialReason: UInt64] = [:]

    func record(_ reason: SSDWriteBudgetDenialReason, count: UInt64 = 1) {
        lock.withLock {
            let current = counts[reason, default: 0]
            counts[reason] = current > .max - count ? .max : current + count
        }
    }

    func snapshot() -> [SSDWriteBudgetDenialReason: UInt64] {
        lock.withLock { counts }
    }

    func reset() {
        lock.withLock { counts.removeAll(keepingCapacity: true) }
    }

    var prometheusMetrics: String {
        let snapshot = snapshot()
        var text = "# HELP darkbloom_ssd_write_budget_admissions_total SSD write-budget admission outcomes by fixed reason.\n"
        text += "# TYPE darkbloom_ssd_write_budget_admissions_total counter\n"
        for reason in SSDWriteBudgetDenialReason.allCases {
            text += "darkbloom_ssd_write_budget_admissions_total{reason=\"\(reason.rawValue)\"} \(snapshot[reason] ?? 0)\n"
        }
        return text
    }
}

/// Root-wide endurance reservations, independent of scheduling/priority tokens.
/// The caller creates the dedicated root and handles the cap == 0 opt-out.
/// Reservations write immediately to the ledger and coalesce `F_FULLFSYNC`
/// barriers off the lock (1 s cadence or 512 MiB dirty threshold); reservations
/// are never refunded on write failure.
final class SSDWriteBudget: Sendable {
    enum AdmissionOutcome: Sendable, Equatable {
        case admitted
        case budgetExhausted
        case contended
        case unavailable
    }

    static let defaultFileName = ".write-budget"
    /// Speculative first-sight bytes, a sub-allowance that still also counts
    /// in the default ledger (`SSDWriteRateLimiter.consumeSpeculative`).
    static let speculativeFileName = ".write-budget-speculative"
    /// The ledger of the default for the disk. The default was 4,000 GB through
    /// 0.11.2: under the owner-value ledger a Mac that had spent it would write
    /// nothing for up to a day after an update, so the default starts its own.
    static let diskDefaultFileName = ".write-budget-default"
    private static let bucketCount = 25
    private static let recordBytes = (2 + bucketCount) * 8 + 32
    /// Short staleness window for serving advisory (`consume: false`) checks
    /// from the in-memory rolling-hour snapshot after a stat verification.
    private static let advisoryCacheTTL: Duration = .seconds(1)
    /// Coalesce `F_FULLFSYNC` barriers off the `flock` and in-process mutex so
    /// concurrent donations never stall or fail with `EWOULDBLOCK`.
    private static let fsyncCadence: Duration = .seconds(1)
    private static let fsyncDirtyByteThreshold: UInt64 = 512 * 1_048_576
    /// Bounded retry budget for cross-process `flock` holds. Brief cross-process
    /// contention succeeds instead of falsely rejecting donations, while a
    /// permanently held external lock still fails closed without blocking forever.
    private static let flockRetryWindow: Duration = .milliseconds(50)
    private static let flockInitialBackoffMicros: useconds_t = 250
    private static let flockMaxBackoffMicros: useconds_t = 4_000

    private struct LedgerKey: Hashable, Sendable {
        let rootDevice: dev_t
        let rootInode: ino_t
        let ledgerDevice: dev_t
        let ledgerInode: ino_t
    }

    private struct FileStatSignature: Equatable {
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        init(_ info: stat) {
            size = info.st_size
            mtimeSec = info.st_mtimespec.tv_sec
            mtimeNsec = info.st_mtimespec.tv_nsec
            ctimeSec = info.st_ctimespec.tv_sec
            ctimeNsec = info.st_ctimespec.tv_nsec
        }
    }

    /// Process-shared state for one physical `(root, ledger)` inode pair so
    /// multiple models in one provider serialize cleanly in-process without
    /// tripping `flock(LOCK_EX | LOCK_NB)` against each other.
    private final class SharedLedger: @unchecked Sendable {
        let lock = NSLock()
        let syncLock = NSLock()
        var cachedRecord: [UInt64]?
        var cachedStat: FileStatSignature?
        var cachedAt: ContinuousClock.Instant?
        var dirtyBytesSinceSync: UInt64 = 0
        var lastSyncAt: ContinuousClock.Instant?
        var syncInFlight = false

        func invalidateCache() {
            cachedRecord = nil
            cachedStat = nil
            cachedAt = nil
        }
    }

    private final class LedgerRegistry: @unchecked Sendable {
        static let shared = LedgerRegistry()

        private final class WeakBox {
            weak var value: SharedLedger?
            init(_ value: SharedLedger) { self.value = value }
        }

        private let lock = NSLock()
        private var entries: [LedgerKey: WeakBox] = [:]

        func ledger(for key: LedgerKey) -> SharedLedger {
            lock.withLock {
                if let existing = entries[key]?.value {
                    return existing
                }
                entries = entries.filter { $0.value.value != nil }
                let created = SharedLedger()
                entries[key] = WeakBox(created)
                return created
            }
        }
    }

    private let root: URL
    var rootURL: URL { root }
    private let rootDevice: dev_t
    private let rootInode: ino_t
    private let ledgerDevice: dev_t
    private let ledgerInode: ino_t
    private let ledger: SharedLedger
    private let fileName: String

    private enum Failure: Error {
        case unsafePath, unavailable, corrupt
    }

    init(root: URL, fileName: String = SSDWriteBudget.defaultFileName) throws {
        self.root = root
        guard [Self.defaultFileName, Self.speculativeFileName, Self.diskDefaultFileName].contains(fileName)
        else { throw Failure.unavailable }
        self.fileName = fileName
        let directory = try Self.openRoot(root)
        defer { close(directory) }
        var rootInfo = stat()
        guard fstat(directory, &rootInfo) == 0 else { throw Failure.unavailable }
        rootDevice = rootInfo.st_dev
        rootInode = rootInfo.st_ino
        var fd = openat(
            directory, fileName,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK,
            S_IRUSR | S_IWUSR)
        let created = fd >= 0
        if fd < 0, errno == EEXIST {
            fd = openat(
                directory, fileName, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        try Self.verify(fd, directory: directory, fileName: fileName)
        var ledgerInfo = stat()
        guard fstat(fd, &ledgerInfo) == 0 else { throw Failure.unavailable }
        ledgerDevice = ledgerInfo.st_dev
        ledgerInode = ledgerInfo.st_ino
        if created {
            try Self.write([1, 0] + Array(repeating: 0, count: Self.bucketCount), to: fd, sync: true)
        }
        // Also complete a creator's directory sync if it died before doing so.
        guard fsync(directory) == 0, fcntl(fd, F_FULLFSYNC) == 0 else {
            throw Failure.unavailable
        }
        ledger = LedgerRegistry.shared.ledger(
            for: LedgerKey(
                rootDevice: rootDevice, rootInode: rootInode,
                ledgerDevice: ledgerDevice, ledgerInode: ledgerInode))
        if created {
            ledger.lock.withLock { ledger.invalidateCache() }
        }
        // Existing ledgers are validated at admission, not construction. A busy
        // or damaged ledger stops writes without disabling cache reads.
    }

    /// Advisory checks (`consume: false`) never mutate the ledger and serve
    /// from the in-process cached rolling-hour snapshot whenever the ledger
    /// inode's stat signature is unchanged within `advisoryCacheTTL` (zero
    /// `flock`, zero disk reads). Consuming calls serialize in-process via
    /// `SharedLedger.lock`, coordinate across processes with a bounded-retry
    /// `flock`, and coalesce `F_FULLFSYNC` outside both locks. Integrity and
    /// unrecoverable I/O failures still fail closed.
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
        let targetHour = UInt64(hour)

        var syncFd: Int32 = -1
        var syncedBytes: UInt64 = 0
        let outcome: AdmissionOutcome = ledger.lock.withLock {
            do {
                let directory = try Self.openRoot(root)
                defer { close(directory) }
                var rootInfo = stat()
                guard fstat(directory, &rootInfo) == 0,
                    rootInfo.st_dev == rootDevice, rootInfo.st_ino == rootInode
                else {
                    ledger.invalidateCache()
                    return .unavailable
                }

                // Hot advisory fast path: verify directory/file identity via
                // stat metadata only, avoiding `flock`, `pread`, and SHA-256
                // when the in-process snapshot is fresh and the file is unchanged.
                if !consume,
                    let cached = ledger.cachedRecord,
                    let expectedStat = ledger.cachedStat,
                    let cachedAt = ledger.cachedAt,
                    ContinuousClock.now < cachedAt + Self.advisoryCacheTTL
                {
                    var live = stat()
                    guard fstatat(directory, fileName, &live, AT_SYMLINK_NOFOLLOW) == 0,
                        (live.st_mode & S_IFMT) == S_IFREG, live.st_nlink == 1,
                        live.st_dev == ledgerDevice, live.st_ino == ledgerInode
                    else {
                        ledger.invalidateCache()
                        return .unavailable
                    }
                    if FileStatSignature(live) == expectedStat {
                        return Self.evaluateAllowance(
                            record: cached, bytes: bytes,
                            capBytesPerDay: capBytesPerDay, hour: targetHour
                        ).allowed ? .admitted : .budgetExhausted
                    }
                    ledger.invalidateCache()
                }

                // A separate open description per disk access preserves proper
                // cross-process `flock` exclusion.
                var fd = openat(
                    directory, fileName, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                guard fd >= 0 else {
                    ledger.invalidateCache()
                    return .unavailable
                }
                defer { if fd >= 0 { close(fd) } }
                var ledgerInfo = stat()
                guard fstat(fd, &ledgerInfo) == 0,
                    ledgerInfo.st_dev == ledgerDevice, ledgerInfo.st_ino == ledgerInode
                else {
                    ledger.invalidateCache()
                    return .unavailable
                }
                let flockOutcome = Self.acquireFlock(fd)
                guard flockOutcome == .admitted else { return flockOutcome }
                var flockHeld = true
                defer { if flockHeld { flock(fd, LOCK_UN) } }

                try Self.verify(fd, directory: directory, fileName: fileName)
                var record = try Self.read(fd)
                let evaluation = Self.evaluateAllowance(
                    record: record, bytes: bytes,
                    capBytesPerDay: capBytesPerDay, hour: targetHour)

                if !evaluation.allowed {
                    var currentStat = stat()
                    if fstat(fd, &currentStat) == 0 {
                        ledger.cachedRecord = record
                        ledger.cachedStat = FileStatSignature(currentStat)
                        ledger.cachedAt = .now
                    }
                    return .budgetExhausted
                }

                if consume, bytes > 0 {
                    record = evaluation.advancedRecord
                    record[record.count - 1] += UInt64(bytes)
                    try Self.verify(fd, directory: directory, fileName: fileName)
                    try Self.write(record, to: fd, sync: false)
                    try Self.verify(fd, directory: directory, fileName: fileName)
                    var writtenStat = stat()
                    guard fstat(fd, &writtenStat) == 0 else { throw Failure.unavailable }
                    let nowInstant = ContinuousClock.now
                    ledger.cachedRecord = record
                    ledger.cachedStat = FileStatSignature(writtenStat)
                    ledger.cachedAt = nowInstant
                    let added = UInt64(bytes)
                    ledger.dirtyBytesSinceSync =
                        ledger.dirtyBytesSinceSync > UInt64.max - added
                        ? UInt64.max
                        : ledger.dirtyBytesSinceSync + added

                    let dueByTime = ledger.lastSyncAt.map { nowInstant >= $0 + Self.fsyncCadence } ?? true
                    let dueByBytes = ledger.dirtyBytesSinceSync >= Self.fsyncDirtyByteThreshold
                    if !ledger.syncInFlight && (dueByTime || dueByBytes) {
                        ledger.syncInFlight = true
                        syncedBytes = ledger.dirtyBytesSinceSync
                        // Release `flock` before transferring `fd` outside both
                        // locks for the coalesced `F_FULLFSYNC` barrier.
                        flock(fd, LOCK_UN)
                        flockHeld = false
                        syncFd = fd
                        fd = -1
                    }
                } else {
                    var currentStat = stat()
                    if fstat(fd, &currentStat) == 0 {
                        ledger.cachedRecord = record
                        ledger.cachedStat = FileStatSignature(currentStat)
                        ledger.cachedAt = .now
                    }
                }
                return .admitted
            } catch {
                ledger.invalidateCache()
                return .unavailable
            }
        }

        if syncFd >= 0 {
            defer { close(syncFd) }
            let synced = ledger.syncLock.withLock {
                fcntl(syncFd, F_FULLFSYNC) == 0
            }
            ledger.lock.withLock {
                ledger.syncInFlight = false
                if synced {
                    ledger.lastSyncAt = .now
                    ledger.dirtyBytesSinceSync =
                        ledger.dirtyBytesSinceSync > syncedBytes
                        ? ledger.dirtyBytesSinceSync - syncedBytes
                        : 0
                }
            }
            if !synced { return .unavailable }
        }
        return outcome
    }

    private static func evaluateAllowance(
        record: [UInt64], bytes: Int, capBytesPerDay: Int, hour: UInt64
    ) -> (allowed: Bool, advancedRecord: [UInt64]) {
        var advanced = record
        let currentHour = max(hour, advanced[1])
        let elapsed = Int(min(currentHour - advanced[1], UInt64(bucketCount)))
        if elapsed > 0 {
            advanced = [1, currentHour] + Array(advanced.dropFirst(2 + elapsed))
                + Array(repeating: 0, count: elapsed)
        }
        // Keep the entire oldest overlapping hour: no write expires before
        // 24 hours, at the cost of up to one extra hour of conservatism.
        let total = advanced.dropFirst(2).reduce(UInt64(0), +)
        let cap = UInt64(capBytesPerDay)
        let allowed = total <= cap && UInt64(bytes) <= cap - total
        return (allowed, advanced)
    }

    private static func acquireFlock(_ fd: Int32) -> AdmissionOutcome {
        let deadline = ContinuousClock.now + flockRetryWindow
        var backoff = flockInitialBackoffMicros
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return .admitted
            }
            let err = errno
            if err == EINTR { continue }
            guard err == EWOULDBLOCK || err == EAGAIN else { return .unavailable }
            let now = ContinuousClock.now
            guard now < deadline else { return .contended }
            let remaining = now.duration(to: deadline)
            let remainingMicros = max(
                1,
                remaining.components.seconds * 1_000_000
                    + remaining.components.attoseconds / 1_000_000_000_000)
            let sleepMicros = useconds_t(min(Int64(backoff), remainingMicros))
            usleep(sleepMicros)
            backoff = min(flockMaxBackoffMicros, backoff &* 2)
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

    private static func write(_ record: [UInt64], to fd: Int32, sync: Bool) throws {
        var data = Data()
        for var word in record.map({ $0.littleEndian }) {
            withUnsafeBytes(of: &word) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: SHA256.hash(data: data))
        // Keep the inode stable for flock. A torn in-place write fails checksum
        // validation permanently, never silently replenishing the allowance.
        let count = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        guard count == data.count else {
            throw Failure.unavailable
        }
        if sync, fcntl(fd, F_FULLFSYNC) != 0 {
            throw Failure.unavailable
        }
    }

    private static func verify(_ fd: Int32, directory: Int32, fileName: String) throws {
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
